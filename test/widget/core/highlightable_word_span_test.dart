import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:pte_app/core/widgets/components/highlightable_word_span.dart';

void main() {
  Future<int Function()> pumpWord(WidgetTester tester) async {
    var toggles = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: HighlightableWordSpan(
              word: 'scientists',
              onTap: () => toggles++,
            ),
          ),
        ),
      ),
    );
    return () => toggles;
  }

  testWidgets('a single click toggles the word once (Round 3 defect D-02)', (
    tester,
  ) async {
    final toggles = await pumpWord(tester);

    await tester.tap(find.text('scientists'));
    await tester.pump(kDoubleTapTimeout);

    expect(toggles(), 1);
  });

  testWidgets('a double-click still toggles the word only once', (
    tester,
  ) async {
    final toggles = await pumpWord(tester);

    await tester.tap(find.text('scientists'));
    await tester.pump(kDoubleTapMinTime);
    await tester.tap(find.text('scientists'));
    await tester.pump(kDoubleTapTimeout);

    expect(toggles(), 1);
  });
}
