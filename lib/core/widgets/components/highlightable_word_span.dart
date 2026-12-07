import 'package:flutter/material.dart';

import 'package:pte_app/core/constants/app_colors.dart';
import 'package:pte_app/core/constants/app_typography.dart';

class HighlightableWordSpan extends StatelessWidget {
  const HighlightableWordSpan({
    super.key,
    required this.word,
    this.highlighted = false,
    this.onTap,
  });

  final String word;
  final bool highlighted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: highlighted,
      button: true,
      onTap: onTap,
      // A single click (the real PTE behaviour) and a double-click (the
      // printed instruction) each toggle the word exactly once: the gesture
      // arena gives a double-click to onDoubleTap only, never to onTap too.
      child: InkWell(
        onTap: onTap,
        onDoubleTap: onTap,
        child: Text(
          word,
          style: AppTypography.examAnswer.copyWith(
            color: AppColors.textPrimary,
            backgroundColor: highlighted
                ? AppColors.transcriptWordHighlight
                : Colors.transparent,
          ),
        ),
      ),
    );
  }
}
