import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:pte_app/core/network/api_exceptions.dart';
import 'package:pte_app/core/security/lockdown_mode.dart';
import 'package:pte_app/core/security/lockdown_service.dart';
import 'package:pte_app/core/sync/media_upload_coordinator.dart';
import 'package:pte_app/core/sync/sync_engine.dart';
import 'package:pte_app/features/exam_attempt/constants/exam_attempt_navigation_constants.dart';
import 'package:pte_app/features/exam_attempt/constants/exam_attempt_strings.dart';
import 'package:pte_app/features/exam_attempt/data/attempt_audio_cache.dart';
import 'package:pte_app/features/exam_attempt/domain/heartbeat_service.dart';
import 'package:pte_app/features/exam_attempt/domain/repositories/exam_attempt_repository.dart';
import 'package:pte_app/features/exam_attempt/domain/repositories/session_entry_repository.dart';
import 'package:pte_app/features/exam_attempt/domain/task_view.dart';
import 'package:pte_app/features/exam_attempt/domain/timer_service.dart';
import 'package:pte_app/features/exam_attempt/domain/timer_snapshot.dart';
import 'package:pte_app/features/exam_attempt/presentation/bloc/exam_attempt_event.dart';
import 'package:pte_app/features/exam_attempt/presentation/bloc/exam_attempt_state.dart';

/// No `BuildContext` here — navigation/side effects are driven by the UI
/// listening to this bloc's state changes, matching Phase 1's `AuthBloc`
/// constraint.
///
/// Depends on sync/media services rather than `AnswerOutboxDao` directly —
/// terminal preparation and resume reconciliation stay behind those service
/// contracts, so the outbox's storage details stay below the Bloc.
class ExamAttemptBloc extends Bloc<ExamAttemptEvent, ExamAttemptState> {
  ExamAttemptBloc({
    required ExamAttemptRepository repository,
    required SessionEntryRepository sessionEntryRepository,
    required SyncEngine syncEngine,
    required TimerService timerService,
    required MediaUploadCoordinator mediaUploadCoordinator,
    required LockdownService lockdownService,
    required HeartbeatService heartbeatService,
    AttemptAudioCache? audioCache,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now,
       _audioCache = audioCache,
       _repository = repository,
       _sessionEntryRepository = sessionEntryRepository,
       _syncEngine = syncEngine,
       _timerService = timerService,
       _mediaUploadCoordinator = mediaUploadCoordinator,
       _lockdownService = lockdownService,
       _heartbeatService = heartbeatService,
       super(const AttemptIdle()) {
    on<SessionResolutionRequested>(_onSessionResolutionRequested);
    on<NextTaskRequested>(_onNextTaskRequested);
    on<TimerSnapshotUpdated>(_onTimerSnapshotUpdated);
    on<TimerTaskAdvancedExternally>(_onTimerTaskAdvancedExternally);
    on<SyncTaskRejectedExternally>(_onSyncTaskRejectedExternally);
    on<ForceSubmitRequested>(_onForceSubmitRequested);
    on<DevPreviewAttemptSeeded>(_onDevPreviewAttemptSeeded);
    on<AppResumed>(_onAppResumed);
    on<SessionClosedDetected>(_onSessionClosedDetected);
    _timerTicksSubscription = _timerService.ticks.listen(
      (snapshot) => add(TimerSnapshotUpdated(snapshot)),
    );
    _taskAdvancedSubscription = _timerService.taskAdvancedExternally.listen(
      (_) => add(const TimerTaskAdvancedExternally()),
    );
    _taskRejectedSubscription = _syncEngine.taskRejectedExternally.listen(
      (pinnedItemPublicId) =>
          add(SyncTaskRejectedExternally(pinnedItemPublicId)),
    );
    _sessionClosedSubscription = _heartbeatService.sessionClosed.listen(
      (_) => add(const SessionClosedDetected()),
    );
  }

  final DateTime Function() _now;
  final AttemptAudioCache? _audioCache;
  final ExamAttemptRepository _repository;
  final SessionEntryRepository _sessionEntryRepository;
  final SyncEngine _syncEngine;
  final TimerService _timerService;
  final MediaUploadCoordinator _mediaUploadCoordinator;
  final LockdownService _lockdownService;
  final HeartbeatService _heartbeatService;
  late final StreamSubscription<TimerSnapshot> _timerTicksSubscription;
  late final StreamSubscription<void> _taskAdvancedSubscription;
  late final StreamSubscription<String> _taskRejectedSubscription;
  late final StreamSubscription<void> _sessionClosedSubscription;

  /// When the current task became active through an advance. `null` after a
  /// fresh start or resume, so reopening the app never triggers the Next
  /// cooldown.
  DateTime? _taskActivatedAt;

  /// Read by the Next button so its own cooldown matches this bloc's.
  DateTime? get taskActivatedAt => _taskActivatedAt;

  /// Tracks the running attempt so a stray `NextTaskRequested` after
  /// completion (or before any attempt started) is a no-op, not a crash.
  String? _attemptPublicId;

  /// The `reason` of the most recently handled `NextTaskRequested` — read
  /// by `_completeAttempt` so `AttemptCompleted.timeExpired` reflects
  /// whether this completion was reached via the auto time's-up advance or
  /// a normal one. Never read for `ForceSubmitRequested`'s own completion
  /// path (force-submit is always user-initiated, never time-triggered).
  AdvanceReason _lastAdvanceReason = AdvanceReason.manual;

  /// Synchronous re-entrancy guard for [_onForceSubmitRequested] — `bloc`'s
  /// default `EventTransformer` is concurrent, so a manual tap
  /// (`ExamAppBar`'s confirm dialog is async and its button is never
  /// disabled mid-submit) can race the exam-clock-zero auto-trigger added in
  /// [_onTimerSnapshotUpdated] (client-side-exam-timer Phase 4, code review
  /// finding): both handlers could otherwise pass the `_attemptPublicId !=
  /// null` check before either's `await _repository.forceSubmit` resolves,
  /// firing the request twice — the loser gets `AttemptAlreadyCompleteException`
  /// from the server and would overwrite an already-emitted `AttemptCompleted`
  /// with `AttemptError`. Set/cleared synchronously (never across an
  /// `await`), so the second concurrent invocation sees it before making any
  /// network call at all.
  bool _forceSubmitInFlight = false;

  Future<void> _onSessionResolutionRequested(
    SessionResolutionRequested event,
    Emitter<ExamAttemptState> emit,
  ) async {
    emit(const AttemptStarting());
    _taskActivatedAt = null;
    String? sessionPublicId;
    var exitGuardActivated = false;
    try {
      sessionPublicId = await _sessionEntryRepository.resolveSessionPublicId(
        event.rawInput,
      );
      final response = event.deviceCheckConfirmed
          ? await _repository.startOrResumeAttempt(
              sessionPublicId,
              deviceCheckConfirmed: true,
            )
          : await _repository.startOrResumeAttempt(sessionPublicId);
      // Guarded by `response.task != null` too, not just `!completed` —
      // a contract-violating completed:false/task:null response must
      // never arm SyncEngine, or it's left running for an attempt that
      // _emitFromResponse below is about to reject as an error, orphaning
      // a background sync session and crashing the next legitimate
      // startSync (QUAL-302, Phase 3 quality gate).
      if (!response.completed && response.task != null) {
        // Lockdown activation runs *before* SyncEngine is armed so the
        // attempt never starts observing timer/canary events while the
        // student's clipboard is still wide open. A failure here aborts
        // the entire start — STRICT-mode attempts MUST NOT begin if
        // fullscreen/shortcut/clipboard hooks aren't installed.
        await _activateLockdownForResponse(response);
        // The submit-before-exit guard applies to every real attempt,
        // including NONE lockdown where anti-cheat fullscreen is disabled.
        // It is a separate native gate and is released only after the
        // backend acknowledges terminal submission.
        await _lockdownService.activateAttemptExitGuard(
          attemptPublicId: response.attemptPublicId,
        );
        exitGuardActivated = true;

        // Resume reconciliation: any Phase 2 outbox rows left over from a
        // prior app session for this attempt get an immediate flush
        // attempt, rather than passively waiting on the next canary event
        // or periodic tick (phase-03 Design Constraints). startSync alone
        // only arms future triggers; flushNow is what makes the attempt
        // actually immediate.
        _syncEngine.startSync(
          response.attemptPublicId,
          encryptionPublicKey: response.encryptionPublicKey,
        );
        await _syncEngine.flushNow(response.attemptPublicId);
      }
      await _emitFromResponse(response, emit, resuming: true);
    } on LockdownActivationException catch (e) {
      // STRICT/STANDARD activation failed. Surface as an
      // [AttemptError] so the UI can render the failure dialog; do
      // NOT touch SyncEngine — nothing was started yet.
      await _rollbackFailedAttemptStart(exitGuardActivated: exitGuardActivated);
      emit(AttemptError(e));
    } catch (e) {
      // Any failure here — SessionResolutionException, a mapped
      // ApiException, or an unexpected shape error from a malformed
      // response — must still reach AttemptError; otherwise the bloc is
      // stranded in AttemptStarting forever (QUAL-301, Phase 3 quality
      // gate, mirroring Phase 1's AuthBloc QUAL-103 fix).
      if (e is ConflictException &&
          e.message == 'DEVICE_CHECK_REQUIRED' &&
          !event.deviceCheckConfirmed &&
          sessionPublicId != null) {
        emit(DeviceCheckRequired(sessionPublicId));
      } else {
        await _rollbackFailedAttemptStart(
          exitGuardActivated: exitGuardActivated,
        );
        emit(AttemptError(_asAttemptException(e)));
      }
    }
  }

  Future<void> _rollbackFailedAttemptStart({
    required bool exitGuardActivated,
  }) async {
    if (exitGuardActivated) {
      try {
        await _lockdownService.abortAttemptExitGuard();
      } on Object catch (_) {
        // Best effort only; the failure state must still be emitted.
      }
    }
    try {
      await _lockdownService.deactivateLockdown();
    } on Object catch (_) {
      // The activation path already rolls back its own partial state. This
      // second cleanup covers a later response/bridge failure.
    }
  }

  /// Maps the response's `lockdownMode` (Phase 1 wire value) to the
  /// service's [LockdownMode] enum and activates accordingly. `NONE` is the
  /// only silent no-op. A missing or unknown policy is a contract failure and
  /// must reach the retryable attempt error instead of opening the task.
  Future<void> _activateLockdownForResponse(
    AttemptTaskResponse response,
  ) async {
    final wire = response.lockdownMode;
    if (wire == null || wire.trim().isEmpty) {
      throw const LockdownPolicyException(
        'Attempt response is missing the pinned lockdown mode',
      );
    }
    final mode = LockdownMode.fromString(wire);
    if (mode == LockdownMode.none) return;
    await _lockdownService.activateLockdown(
      mode: mode,
      attemptPublicId: response.attemptPublicId,
    );
  }

  Future<void> _onNextTaskRequested(
    NextTaskRequested event,
    Emitter<ExamAttemptState> emit,
  ) async {
    final currentState = state;
    if (currentState is! AttemptInProgress ||
        currentState.submissionStatus != AttemptSubmissionStatus.ready) {
      return;
    }
    // Only the first request for a task may move it: a second one (double
    // tap, auto-advance plus tap, rejection signal) names a task that is no
    // longer displayed and must not skip the next one.
    final fromId = event.fromPinnedItemPublicId;
    if (fromId != null && fromId != currentState.task.pinnedItemPublicId) {
      return;
    }
    // A student's tap right after a task became active is most likely a
    // double tap meant for the previous task.
    final activatedAt = _taskActivatedAt;
    if (event.userInitiated &&
        activatedAt != null &&
        _now().difference(activatedAt) <
            ExamAttemptNavigationConstants.nextCooldown) {
      return;
    }
    _lastAdvanceReason = event.reason;

    var progress = currentState;
    if (progress.currentIndex + 1 >= progress.allTasks.length) {
      // The prefetched list says this is the last task. Trust it only when
      // the server agrees; otherwise the list came from the single-task
      // fallback and the exam must not end here.
      if (_isLastAccordingToServer(progress.task)) {
        add(ForceSubmitRequested(reason: event.reason));
        return;
      }
      final reloaded = await _reloadTaskList(progress);
      if (reloaded == null) return;
      progress = reloaded;
    }

    final nextIndex = progress.currentIndex + 1;
    final nextTask = progress.allTasks[nextIndex];
    _taskActivatedAt = _now();
    _syncEngine.setActiveTask(nextTask.pinnedItemPublicId);
    _timerService.seedFromTask(nextTask);
    _timerService.startPolling(currentState.attemptPublicId);
    _heartbeatService.start(currentState.attemptPublicId);
    emit(
      progress.copyWith(
        currentIndex: nextIndex,
        timerSnapshot: _timerService.currentSnapshot,
      ),
    );
  }

  /// `orderIndex` is the task's own fixed position in the whole attempt and
  /// `totalTasks` the attempt's task count, so this does not depend on where
  /// the server pointer currently is.
  bool _isLastAccordingToServer(TaskView task) =>
      task.orderIndex + 1 >= task.totalTasks;

  /// Re-reads the remaining tasks when the local list ran out although the
  /// server still has later ones. Returns the state with [current] followed by
  /// those later tasks, or `null` (stay on the task, student can tap again)
  /// when the fetch fails, the attempt moved on, or nothing follows.
  Future<AttemptInProgress?> _reloadTaskList(AttemptInProgress current) async {
    final List<TaskView> remaining;
    try {
      remaining = await _fetchRemainingTasks(current.attemptPublicId);
    } catch (_) {
      return null;
    }
    final latest = state;
    if (latest is! AttemptInProgress ||
        latest.submissionStatus != AttemptSubmissionStatus.ready ||
        latest.task.pinnedItemPublicId != current.task.pinnedItemPublicId) {
      return null;
    }
    final later = remaining
        .where((t) => t.orderIndex > current.task.orderIndex)
        .toList();
    if (later.isEmpty) return null;
    return latest.copyWith(allTasks: [current.task, ...later], currentIndex: 0);
  }

  Future<List<TaskView>> _fetchRemainingTasks(String attemptPublicId) async {
    final responses = await _repository.fetchAllTasks(attemptPublicId);
    return responses
        .where((r) => !r.completed && r.task != null)
        .map((r) => r.task!)
        .toList();
  }

  Exception _asAttemptException(Object error) =>
      error is Exception ? error : UnknownApiException(error.toString());

  /// Also wires the whole-attempt local countdown reaching zero to the same
  /// force-submit path a manual tap uses (client-side-exam-timer Phase 4,
  /// FR-05) — no server-side deadline check to block it now that server-side
  /// enforcement is gone entirely, so the client is the only thing that can
  /// close out the attempt when the exam clock runs out. Edge-triggered
  /// (fires once, on the >0 -> ==0 transition) rather than on every
  /// subsequent zero tick — also correctly never fires at all for an
  /// attempt predating `examEndTime` (its `examRemaining` is always zero
  /// from the very first tick, so this transition never happens).
  void _onTimerSnapshotUpdated(
    TimerSnapshotUpdated event,
    Emitter<ExamAttemptState> emit,
  ) {
    final currentState = state;
    if (currentState is! AttemptInProgress) return;
    if (currentState.submissionStatus != AttemptSubmissionStatus.ready) {
      return;
    }
    final examJustExpired =
        event.snapshot.examRemaining == Duration.zero &&
        currentState.timerSnapshot.examRemaining > Duration.zero;
    emit(currentState.copyWith(timerSnapshot: event.snapshot));
    if (examJustExpired) {
      add(const ForceSubmitRequested());
    }
  }

  Future<void> _onTimerTaskAdvancedExternally(
    TimerTaskAdvancedExternally event,
    Emitter<ExamAttemptState> emit,
  ) {
    return _onNextTaskRequested(const NextTaskRequested(), emit);
  }

  Future<void> _onSyncTaskRejectedExternally(
    SyncTaskRejectedExternally event,
    Emitter<ExamAttemptState> emit,
  ) {
    return _onNextTaskRequested(
      NextTaskRequested(fromPinnedItemPublicId: event.pinnedItemPublicId),
      emit,
    );
  }

  Future<void> _onForceSubmitRequested(
    ForceSubmitRequested event,
    Emitter<ExamAttemptState> emit,
  ) async {
    final attemptPublicId = _attemptPublicId;
    final currentState = state;
    if (attemptPublicId == null ||
        _forceSubmitInFlight ||
        currentState is! AttemptInProgress ||
        currentState.submissionStatus == AttemptSubmissionStatus.submitting) {
      return;
    }
    _forceSubmitInFlight = true;
    _lastAdvanceReason = event.reason;
    emit(
      currentState.copyWith(
        submissionStatus: AttemptSubmissionStatus.submitting,
        clearSubmissionError: true,
      ),
    );
    try {
      // A recorded response only enters the answer outbox after its media
      // upload is ready. Resolve media first, then flush every answer row
      // (including the currently displayed task) before asking the server to
      // close the attempt.
      await _mediaUploadCoordinator.flushBeforeSubmit(attemptPublicId);
      await _syncEngine.flushBeforeSubmit(attemptPublicId);
      final response = await _repository.forceSubmit(attemptPublicId);
      if (!response.completed || response.attemptStatus != 'SUBMITTED') {
        throw const UnknownApiException(
          'Server did not acknowledge the attempt as submitted.',
        );
      }
      // Same terminal outcome as the natural end-of-tasks path in
      // _emitFromResponse — force-submit and running out of tasks are
      // indistinguishable from the UI's perspective (phase-07 Design
      // Constraints).
      await _completeAttempt(
        attemptPublicId,
        emit,
        attemptNumber: response.attemptNumber,
        remainingRetries: response.remainingRetries,
        canRetry: response.canRetry,
      );
    } catch (e) {
      if (_isSessionClosed(e)) {
        await _endBecauseSessionClosed(attemptPublicId, emit);
        return;
      }
      final latestState = state;
      if (latestState is AttemptInProgress &&
          latestState.attemptPublicId == attemptPublicId) {
        emit(
          latestState.copyWith(
            submissionStatus: AttemptSubmissionStatus.retryableFailure,
            submissionError: _asAttemptException(e),
          ),
        );
      }
    } finally {
      _forceSubmitInFlight = false;
    }
  }

  /// Re-fetches all tasks from the server to get fresh timer values, then
  /// re-emits `AttemptInProgress` with the refreshed list. Preserves the
  /// student's current position by matching `pinnedItemPublicId`. Falls back
  /// to simply re-arming the timer if `fetchAllTasks` fails.
  Future<void> _onAppResumed(
    AppResumed event,
    Emitter<ExamAttemptState> emit,
  ) async {
    final attemptPublicId = _attemptPublicId;
    if (attemptPublicId == null) return;

    final currentState = state;
    if (currentState is! AttemptInProgress) {
      _timerService.startPolling(attemptPublicId);
      return;
    }
    if (currentState.submissionStatus == AttemptSubmissionStatus.submitting) {
      return;
    }

    AttemptTaskResponse? terminalResponse;
    try {
      final responses = await _repository.fetchAllTasks(attemptPublicId);
      for (final response in responses) {
        if (response.completed) {
          terminalResponse = response;
          break;
        }
      }
      if (terminalResponse != null) {
        if (terminalResponse.attemptStatus != 'SUBMITTED') {
          throw const UnknownApiException(
            'Server returned a terminal attempt without submission acknowledgement.',
          );
        }
        await _completeAttempt(
          terminalResponse.attemptPublicId,
          emit,
          attemptNumber: terminalResponse.attemptNumber,
          remainingRetries: terminalResponse.remainingRetries,
          canRetry: terminalResponse.canRetry,
        );
        return;
      }
      final freshTasks = responses
          .where((r) => !r.completed && r.task != null)
          .map((r) => r.task!)
          .toList();

      if (freshTasks.isEmpty) {
        _timerService.startPolling(attemptPublicId);
        return;
      }

      final currentPinnedId = currentState.task.pinnedItemPublicId;
      final resumeIndex = freshTasks.indexWhere(
        (t) => t.pinnedItemPublicId == currentPinnedId,
      );
      final safeIndex = resumeIndex < 0 ? 0 : resumeIndex;
      final resumeTask = freshTasks[safeIndex];

      _prefetchAudio(freshTasks);
      _syncEngine.setActiveTask(resumeTask.pinnedItemPublicId);
      _timerService.seedFromTask(resumeTask);
      _timerService.startPolling(attemptPublicId);
      emit(
        currentState.copyWith(
          allTasks: freshTasks,
          currentIndex: safeIndex,
          timerSnapshot: _timerService.currentSnapshot,
        ),
      );
    } catch (e) {
      if (terminalResponse != null) {
        final latestState = state;
        if (latestState is AttemptInProgress &&
            latestState.attemptPublicId == attemptPublicId) {
          emit(
            latestState.copyWith(
              submissionStatus: AttemptSubmissionStatus.retryableFailure,
              submissionError: _asAttemptException(e),
            ),
          );
        }
      }
      _timerService.startPolling(attemptPublicId);
    }
  }

  /// Shared terminal teardown for both the natural end-of-tasks path
  /// ([_emitFromResponse]) and [_onForceSubmitRequested] — kept as one
  /// place so the two paths can't drift out of sync (phase-07 Design
  /// Constraints: force-submit must reach the identical terminal state).
  Future<void> _completeAttempt(
    String attemptPublicId,
    Emitter<ExamAttemptState> emit, {
    int attemptNumber = 1,
    int remainingRetries = 0,
    bool canRetry = false,
  }) async {
    // Server acknowledgement is necessary but not sufficient for leaving the
    // guarded shell: the native bridge must also accept the explicit unlock.
    // If it fails, let the caller keep the attempt active and expose Retry;
    // forceSubmit is idempotent, so the next retry can re-run this boundary.
    await _lockdownService.allowExitAfterSubmission();
    await _tearDownAttempt();
    final timeExpired = _lastAdvanceReason == AdvanceReason.timeExpired;
    _lastAdvanceReason = AdvanceReason.manual;
    emit(
      AttemptCompleted(
        attemptPublicId,
        timeExpired: timeExpired,
        attemptNumber: attemptNumber,
        remainingRetries: remainingRetries,
        canRetry: canRetry,
      ),
    );
  }

  bool _isSessionClosed(Object error) =>
      error is ForbiddenException &&
      error.message == ExamAttemptStrings.sessionClosedCode;

  Future<void> _onSessionClosedDetected(
    SessionClosedDetected event,
    Emitter<ExamAttemptState> emit,
  ) async {
    final attemptPublicId = _attemptPublicId;
    if (attemptPublicId == null) return;
    await _endBecauseSessionClosed(attemptPublicId, emit);
  }

  /// The session closed under the student: the server already submitted the
  /// attempt with whatever it had received, so there is nothing left to
  /// retry. Stops all sync, releases the exam guard and lets the student leave.
  Future<void> _endBecauseSessionClosed(
    String attemptPublicId,
    Emitter<ExamAttemptState> emit,
  ) async {
    if (_attemptPublicId != attemptPublicId) return;
    try {
      await _lockdownService.allowExitAfterSubmission();
    } on Object catch (_) {
      // The exam is over either way; a failing native unlock must not keep
      // the student on a screen that can no longer do anything.
    }
    await _tearDownAttempt();
    _lastAdvanceReason = AdvanceReason.manual;
    emit(AttemptSessionClosed(attemptPublicId));
  }

  /// Background download of the attempt's listening audio and task images so
  /// prompts keep playing and images keep showing offline. Never blocks or
  /// fails the exam: a task whose media is not cached simply streams.
  void _prefetchAudio(List<TaskView> tasks) {
    final cache = _audioCache;
    if (cache == null) return;
    unawaited(
      cache
          .prefetch(tasks.expand((t) => [t.imageUrl, t.audioUrl]))
          .catchError((Object _) {}),
    );
  }

  Future<void> _tearDownAttempt() async {
    _attemptPublicId = null;
    unawaited(_audioCache?.clear());
    _syncEngine.setActiveTask(null);
    _syncEngine.stopSync();
    _timerService.stop();
    _heartbeatService.stop();
    _mediaUploadCoordinator.stop();
    // Tear down lockdown AFTER the academic-flow stop chain so a
    // fullscreen/clipboard platform call that errors doesn't leave the
    // student's UI in a half-restored state while the timer is still
    // ticking (phase-04 Design Constraints). Teardown itself is
    // idempotent — running it twice in a row is a no-op.
    // Native close permission was granted above, after the server
    // acknowledgement, so a local completion screen cannot be the unlock
    // signal by itself.
    try {
      await _lockdownService.deactivateLockdown();
    } on Object catch (_) {
      // Lockdown teardown must never throw out of this path — the
      // attempt is terminal, the student's screen state must reflect
      // that even if a platform call glitched on the way out.
    }
    try {
      await _lockdownService.deactivateAttemptExitGuard();
    } on Object catch (_) {
      // The native permission is already open; a failed flag teardown cannot
      // turn the completion surface into an unacknowledged exit path.
    }
  }

  /// The server pointer only moves when an answer is submitted online, so a
  /// restart after offline work would reopen an earlier task. Move forward to
  /// the furthest task that holds a local answer; never back to a closed one.
  Future<int> _furthestAnsweredIndex(
    String attemptPublicId,
    List<TaskView> allTasks,
    int serverIndex,
  ) async {
    final answered = await _syncEngine.answeredTaskIds(attemptPublicId);
    var furthest = serverIndex;
    for (var i = serverIndex + 1; i < allTasks.length; i++) {
      if (answered.contains(allTasks[i].pinnedItemPublicId)) furthest = i;
    }
    return furthest;
  }

  Future<void> _emitFromResponse(
    AttemptTaskResponse response,
    Emitter<ExamAttemptState> emit, {
    bool resuming = false,
  }) async {
    if (response.completed) {
      if (response.attemptStatus != 'SUBMITTED') {
        throw const UnknownApiException(
          'Server returned a terminal attempt without submission acknowledgement.',
        );
      }
      await _completeAttempt(
        response.attemptPublicId,
        emit,
        attemptNumber: response.attemptNumber,
        remainingRetries: response.remainingRetries,
        canRetry: response.canRetry,
      );
      return;
    }

    final task = response.task;
    if (task == null) {
      // Contract violation (completed:false with no task) — surfaced as
      // an error rather than crash-dereferencing a null task.
      emit(
        const AttemptError(
          UnknownApiException(
            'Attempt response missing task while not completed.',
          ),
        ),
      );
      return;
    }

    _attemptPublicId = response.attemptPublicId;

    // Prefetch all tasks so local navigation needs no server round-trips.
    // Falls back to single-task mode on error — exam still runs correctly.
    List<TaskView> allTasks;
    try {
      allTasks = await _fetchRemainingTasks(response.attemptPublicId);
      if (allTasks.isEmpty) allTasks = [task];
    } catch (_) {
      allTasks = [task];
    }

    final currentIndex = allTasks.indexWhere(
      (t) => t.pinnedItemPublicId == task.pinnedItemPublicId,
    );
    var safeIndex = currentIndex < 0 ? 0 : currentIndex;
    if (resuming) {
      safeIndex = await _furthestAnsweredIndex(
        response.attemptPublicId,
        allTasks,
        safeIndex,
      );
    }
    final activeTask = allTasks[safeIndex];

    _prefetchAudio(allTasks);
    _syncEngine.setActiveTask(activeTask.pinnedItemPublicId);
    // Started on every in-progress transition, not just the first — a
    // no-op while already running (MediaUploadCoordinator.start()'s own
    // guard), so any READ_ALOUD row left over from a prior app session
    // resumes its background canary/periodic retry loop rather than being
    // limited to whatever attempt was running when it was first recorded
    // (phase-06 Design Constraints).
    _mediaUploadCoordinator.start();
    _timerService.seedFromTask(activeTask);
    _timerService.startPolling(response.attemptPublicId);
    // 15s heartbeat, independent of TimerService's per-task lifecycle and
    // SyncEngine's active-task exclusion (client-side-exam-timer Phase 4) —
    // called on every in-progress transition like the two services above,
    // but HeartbeatService.start is itself idempotent for the same attempt
    // (its own doc comment), so this never restarts the cadence per task.
    _heartbeatService.start(response.attemptPublicId);
    emit(
      AttemptInProgress(
        response.attemptPublicId,
        activeTask,
        _timerService.currentSnapshot,
        allTasks: allTasks,
        currentIndex: safeIndex,
        examMode: response.examMode,
      ),
    );
  }

  /// `kDebugMode`-only path (see [DevPreviewAttemptSeeded]'s doc) — same
  /// seeding [_emitFromResponse] does for a real in-progress response, minus
  /// the `completed`/`task == null` branches a fixture never needs. Works
  /// against the fake `dev-preview-attempt` ID with no real backend at all
  /// (client-side-exam-timer Phase 3): `TimerService` no longer makes any
  /// network call — `startPolling` just arms the local tick/phase-transition
  /// timers against whatever `seedFromTask` already computed.
  void _onDevPreviewAttemptSeeded(
    DevPreviewAttemptSeeded event,
    Emitter<ExamAttemptState> emit,
  ) {
    const attemptPublicId = 'dev-preview-attempt';
    _attemptPublicId = attemptPublicId;
    _syncEngine.setActiveTask(event.task.pinnedItemPublicId);
    _mediaUploadCoordinator.start();
    _timerService.seedFromTask(event.task);
    _timerService.startPolling(attemptPublicId);
    // Not heartbeatService.start() here, unlike _emitFromResponse — this is
    // a fake, backend-less fixture id (code review finding: pinging the real
    // endpoint every 15s for an attempt that doesn't exist just produces
    // recurring warning-log noise during dev preview, with no upside).
    emit(
      AttemptInProgress(
        attemptPublicId,
        event.task,
        _timerService.currentSnapshot,
        examMode: 'OFFICIAL_EXAM',
      ),
    );
  }

  @override
  Future<void> close() {
    unawaited(_timerTicksSubscription.cancel());
    unawaited(_taskAdvancedSubscription.cancel());
    unawaited(_taskRejectedSubscription.cancel());
    unawaited(_sessionClosedSubscription.cancel());
    // Best-effort: if the bloc is being torn down while a lockdown
    // session is still active (force-quit, hot-restart, etc.) we want
    // the window back to a normal state. Errors are silently ignored
    // because there's no UI to surface them on at this point.
    unawaited(_lockdownService.deactivateLockdown());
    _heartbeatService.dispose();
    return super.close();
  }
}
