import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:logger/logger.dart';

import 'package:pte_app/core/network/api_exceptions.dart';
import 'package:pte_app/core/network/cloudinary_upload_result.dart';
import 'package:pte_app/core/network/media_repository.dart';
import 'package:pte_app/core/network/network_canary.dart';
import 'package:pte_app/core/network/raw_upload_client.dart';
import 'package:pte_app/core/storage/app_database.dart';
import 'package:pte_app/core/storage/dao/answer_outbox_dao.dart';
import 'package:pte_app/core/storage/dao/pending_media_upload_dao.dart';
import 'package:pte_app/core/storage/pending_media_upload_status.dart';
import 'package:pte_app/core/sync/rate_limit_backoff.dart';
import 'package:pte_app/core/sync/submission_preparation_exception.dart';
import 'package:pte_app/core/sync/sync_engine.dart';

/// Drives every `PendingMediaUploadTable` row through presign → upload →
/// complete, then hands the resolved `mediaPublicId` to Phase 2's answer
/// outbox. A separate track from [SyncEngine] on purpose — it never
/// touches `AnswerOutboxTable` directly except for the single final
/// `upsertAnswer` call once a row reaches
/// [PendingMediaUploadStatus.ready] (phase-06 Design Constraints).
///
/// Reuses [SyncEngine]'s [PeriodicTimerFactory] typedef and the shared
/// [NetworkCanary] singleton instance rather than standing up a second
/// independent canary/timer pair — a literal shared `Timer` isn't a
/// coherent concept between two unrelated consumers with different
/// callbacks, so this coordinator runs its own periodic timer using the
/// same injectable-timer shape Phase 2 already established for
/// deterministic tests.
class MediaUploadCoordinator {
  MediaUploadCoordinator({
    required PendingMediaUploadDao mediaDao,
    required AnswerOutboxDao outboxDao,
    required MediaRepository mediaRepository,
    required RawUploadClient rawUploadClient,
    required NetworkCanary canary,
    Duration periodicInterval = const Duration(seconds: 30),
    PeriodicTimerFactory? createPeriodicTimer,
    Logger? logger,
    String contentType = 'audio/wav',
    RateLimitBackoff? backoff,
  }) : _mediaDao = mediaDao,
       _outboxDao = outboxDao,
       _mediaRepository = mediaRepository,
       _rawUploadClient = rawUploadClient,
       _canary = canary,
       _periodicInterval = periodicInterval,
       _createPeriodicTimer = createPeriodicTimer ?? Timer.periodic,
       _logger = logger ?? Logger(),
       _contentType = contentType,
       _backoff = backoff ?? RateLimitBackoff();

  final PendingMediaUploadDao _mediaDao;
  final AnswerOutboxDao _outboxDao;
  final MediaRepository _mediaRepository;
  final RawUploadClient _rawUploadClient;
  final NetworkCanary _canary;
  final Duration _periodicInterval;
  final PeriodicTimerFactory _createPeriodicTimer;
  final Logger _logger;
  final String _contentType;
  final RateLimitBackoff _backoff;

  StreamSubscription<void>? _canarySubscription;
  Timer? _periodicTimer;
  bool _isScanning = false;

  /// Guards a single row against concurrent advancement from two different
  /// triggers — e.g. [attemptUpload] firing right after recording stops at
  /// the same moment a periodic [scanAll] tick reaches the same row. Keyed
  /// on `attemptPublicId|pinnedItemPublicId`; [scanAll]'s own `_isScanning`
  /// only single-flights the scan loop itself, not a directly-called
  /// [attemptUpload] racing it.
  final Map<String, Future<void>> _inFlightRows = {};

  /// Starts the background scan loop — a connectivity-restore subscription
  /// plus a periodic fallback tick, so an offline-recorded row is retried
  /// beyond its initial post-recording attempt (phase-06 Design
  /// Constraints). Safe to call more than once; a second call is a no-op
  /// while already running.
  void start() {
    if (_canarySubscription != null || _periodicTimer != null) return;
    _canarySubscription = _canary.available.listen((_) => unawaited(scanAll()));
    _periodicTimer = _createPeriodicTimer(
      _periodicInterval,
      (_) => unawaited(scanAll()),
    );
  }

  void stop() {
    unawaited(_canarySubscription?.cancel());
    _canarySubscription = null;
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  /// Immediate one-off attempt for a specific row — called right after
  /// recording stops, independent of the scan loop's cadence.
  Future<void> attemptUpload(
    String attemptPublicId,
    String pinnedItemPublicId,
  ) async {
    if (_backoff.isActive) return;
    final row = await _mediaDao.getRow(attemptPublicId, pinnedItemPublicId);
    if (row == null || row.status == PendingMediaUploadStatus.ready.name) {
      return;
    }
    await _advance(row);
  }

  /// Scans every non-[PendingMediaUploadStatus.ready] row and attempts to
  /// advance each one. Single-flight, mirroring [SyncEngine._flush]'s
  /// `_isFlushing` guard.
  Future<void> scanAll() async {
    if (_isScanning || _backoff.isActive) return;
    _isScanning = true;
    try {
      final rows = await _mediaDao.queryNonReady();
      for (final row in rows) {
        await _advance(row);
        // A 429 mid-scan must stop the rest of this pass immediately —
        // see SyncEngine._flush's identical reasoning (phase-07 Design
        // Constraints).
        if (_backoff.isActive) break;
      }
    } finally {
      _isScanning = false;
    }
  }

  /// Completes all locally captured recordings for one attempt for one
  /// bounded pass. A recording that remains non-ready is reported to the
  /// terminal-submit caller; the background coordinator remains active and
  /// can retry it later without keeping this request open indefinitely.
  Future<void> flushBeforeSubmit(String attemptPublicId) async {
    if (_backoff.isActive) {
      throw const SubmissionPreparationException(
        kind: SubmissionPreparationKind.media,
        pendingCount: 1,
      );
    }
    final rows = await _mediaDao.queryNonReadyByAttempt(attemptPublicId);
    for (final row in rows) {
      await _advance(row);
    }
    final remaining = await _mediaDao.queryNonReadyByAttempt(attemptPublicId);
    if (remaining.isNotEmpty) {
      throw SubmissionPreparationException(
        kind: SubmissionPreparationKind.media,
        pendingCount: remaining.length,
      );
    }
  }

  Future<void> _advance(PendingMediaUpload initial) async {
    final key = '${initial.attemptPublicId}|${initial.pinnedItemPublicId}';
    final existing = _inFlightRows[key];
    if (existing != null) {
      await existing;
      return;
    }
    final future = _advanceInternal(initial);
    _inFlightRows[key] = future;
    try {
      await future;
    } finally {
      unawaited(_inFlightRows.remove(key));
    }
  }

  Future<void> _advanceInternal(PendingMediaUpload initial) async {
    var current = initial;
    try {
      if (await _isEmptyBeforeUpload(current)) {
        // The server refuses a zero-byte upload (sizeBytes must be positive),
        // so such a row would block submit forever. The student recorded
        // nothing, which is a blank answer: the backend scores it 0 by rule.
        _logger.w(
          'Recording for ${current.pinnedItemPublicId} is empty; submitting a blank answer',
        );
        await _finishRow(current, payload: '');
        return;
      }
      while (current.status != PendingMediaUploadStatus.ready.name) {
        current = await switch (PendingMediaUploadStatus.values.byName(
          current.status,
        )) {
          PendingMediaUploadStatus.recorded => _presign(current),
          PendingMediaUploadStatus.uploading => _upload(current),
          PendingMediaUploadStatus.uploaded ||
          PendingMediaUploadStatus.completing => _complete(current),
          PendingMediaUploadStatus.ready => current,
        };
      }
      await _submitToOutbox(current);
      _backoff.reset();
    } on RateLimitException catch (e) {
      // Shares the same gateway rate limit as SyncEngine's answer
      // submission (requestPresign/completeUpload both go through
      // ApiClient) — back off every row, not just this one, until the
      // cooldown elapses (phase-07 Design Constraints). The raw PUT to
      // MinIO never throws this: it doesn't go through the gateway.
      _backoff.registerRateLimited(retryAfter: e.retryAfter);
      _logger.w('Media upload rate-limited, backing off', error: e);
    } catch (e, stackTrace) {
      // Left at whatever status it reached — retried on the next
      // canary/periodic trigger, mirroring SyncEngine's leave-pending
      // behavior. No terminal-rejected equivalent exists for the media
      // pipeline (phase-06 Risks: unbounded retry is the correct
      // behavior here, not a gap).
      _logger.w(
        'Media upload advance failed for ${current.pinnedItemPublicId}, left at ${current.status} for next tick',
        error: e,
        stackTrace: stackTrace,
      );
      await _mediaDao.markError(
        current.attemptPublicId,
        current.pinnedItemPublicId,
        e.toString(),
      );
    }
  }

  Future<PendingMediaUpload> _presign(PendingMediaUpload row) async {
    final fileSize = await File(row.localFilePath).length();
    final presign = await _mediaRepository.requestPresign(
      _contentType,
      sizeBytes: fileSize,
    );
    final expiresAt = DateTime.now()
        .add(Duration(seconds: presign.expiresInSeconds))
        .millisecondsSinceEpoch;
    await _mediaDao.markUploading(
      row.attemptPublicId,
      row.pinnedItemPublicId,
      mediaPublicId: presign.mediaPublicId,
      uploadUrl: presign.uploadUrl,
      uploadUrlExpiresAt: expiresAt,
      apiKey: presign.apiKey,
      timestamp: presign.timestamp,
      signature: presign.signature,
      folder: presign.folder,
      resourceType: presign.resourceType,
      publicId: presign.publicId,
    );
    // Built locally rather than re-queried — every field just written is
    // already known here, and nothing else can write to this row
    // concurrently (single coordinator, per-row in-flight guard).
    return row.copyWith(
      mediaPublicId: Value(presign.mediaPublicId),
      uploadUrl: Value(presign.uploadUrl),
      uploadUrlExpiresAt: Value(expiresAt),
      cloudinaryApiKey: Value(presign.apiKey),
      cloudinaryTimestamp: Value(presign.timestamp),
      cloudinaryUploadSignature: Value(presign.signature),
      cloudinaryFolder: Value(presign.folder),
      cloudinaryResourceType: Value(presign.resourceType),
      cloudinaryPublicId: Value(presign.publicId),
      status: PendingMediaUploadStatus.uploading.name,
    );
  }

  Future<PendingMediaUpload> _upload(PendingMediaUpload row) async {
    final file = File(row.localFilePath);
    var current = row;

    // Rows written by an older app version, or a process killed before the
    // presign fields were committed, must obtain a complete fresh signature
    // before talking to Cloudinary.
    if (current.cloudinaryApiKey == null ||
        current.cloudinaryTimestamp == null ||
        current.cloudinaryUploadSignature == null ||
        current.cloudinaryFolder == null ||
        current.cloudinaryResourceType == null ||
        current.cloudinaryPublicId == null) {
      current = await _presign(current);
    }

    // Proactive check to avoid a doomed request — the failure-driven
    // fallback below still exists regardless, since a URL can expire in
    // the gap between this check and the request actually landing
    // (phase-06 Design Constraints).
    final expiresAt = current.uploadUrlExpiresAt;
    if (expiresAt != null &&
        DateTime.now().millisecondsSinceEpoch >= expiresAt) {
      current = await _presign(current);
    }

    // Retry once with a fresh presign if the URL turns out expired/invalid.
    // Never re-record — only the PUT is repeated, against the same local file.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final result = await _rawUploadClient.upload(
          uploadUrl: current.uploadUrl!,
          file: file,
          contentType: _contentType,
          apiKey: current.cloudinaryApiKey!,
          timestamp: current.cloudinaryTimestamp!,
          signature: current.cloudinaryUploadSignature!,
          folder: current.cloudinaryFolder!,
          publicId: current.cloudinaryPublicId!.split('/').last,
        );
        await _mediaDao.markUploaded(
          current.attemptPublicId,
          current.pinnedItemPublicId,
          result: result,
        );
        return current.copyWith(
          cloudinaryPublicId: Value(result.publicId),
          cloudinaryAssetId: Value(result.assetId),
          cloudinarySecureUrl: Value(result.secureUrl),
          cloudinaryResourceType: Value(result.resourceType),
          cloudinaryFormat: Value(result.format),
          cloudinaryBytes: Value(result.bytes),
          cloudinaryDurationSeconds: Value(result.durationSeconds),
          cloudinaryVersion: Value(result.version),
          cloudinarySignature: Value(result.signature),
          status: PendingMediaUploadStatus.uploaded.name,
        );
      } on RawUploadException catch (e) {
        if (!e.looksExpired || attempt == 1) rethrow;
        current = await _presign(current);
      }
    }

    return current.copyWith(status: PendingMediaUploadStatus.uploaded.name);
  }

  Future<PendingMediaUpload> _complete(PendingMediaUpload row) async {
    await _mediaDao.markCompleting(row.attemptPublicId, row.pinnedItemPublicId);
    await _mediaRepository.completeUpload(
      row.mediaPublicId!,
      _completionFrom(row),
    );
    await _mediaDao.markReady(row.attemptPublicId, row.pinnedItemPublicId);
    return row.copyWith(status: PendingMediaUploadStatus.ready.name);
  }

  CloudinaryUploadResult _completionFrom(PendingMediaUpload row) {
    final publicId = row.cloudinaryPublicId;
    final assetId = row.cloudinaryAssetId;
    final secureUrl = row.cloudinarySecureUrl;
    final resourceType = row.cloudinaryResourceType;
    final bytes = row.cloudinaryBytes;
    final version = row.cloudinaryVersion;
    final signature = row.cloudinarySignature;
    if (publicId == null ||
        assetId == null ||
        secureUrl == null ||
        resourceType == null ||
        bytes == null ||
        version == null ||
        signature == null) {
      throw StateError('Cloudinary completion metadata is missing');
    }
    return CloudinaryUploadResult(
      publicId: publicId,
      assetId: assetId,
      secureUrl: secureUrl,
      resourceType: resourceType,
      format: row.cloudinaryFormat,
      bytes: bytes,
      durationSeconds: row.cloudinaryDurationSeconds,
      version: version,
      signature: signature,
    );
  }

  /// True when the bytes never reached Cloudinary and the local file is
  /// missing or empty, so there is nothing that could ever be uploaded.
  Future<bool> _isEmptyBeforeUpload(PendingMediaUpload row) async {
    final status = PendingMediaUploadStatus.values.byName(row.status);
    if (status != PendingMediaUploadStatus.recorded &&
        status != PendingMediaUploadStatus.uploading) {
      return false;
    }
    final file = File(row.localFilePath);
    return !await file.exists() || await file.length() == 0;
  }

  Future<void> _submitToOutbox(PendingMediaUpload row) =>
      _finishRow(row, payload: row.mediaPublicId!);

  Future<void> _finishRow(
    PendingMediaUpload row, {
    required String payload,
  }) async {
    await _outboxDao.upsertAnswer(
      attemptPublicId: row.attemptPublicId,
      pinnedItemPublicId: row.pinnedItemPublicId,
      payload: payload,
    );
    await _mediaDao.deleteRow(row.attemptPublicId, row.pinnedItemPublicId);
    // The answer now references the server-side media id, so the local WAV is
    // no longer needed. Best-effort: a failed delete must never undo a
    // finished upload.
    try {
      final file = File(row.localFilePath);
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (e) {
      _logger.w('Could not delete uploaded recording file', error: e);
    }
  }
}
