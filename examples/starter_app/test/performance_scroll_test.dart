import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:starter_app/core/app_performance.dart';

void main() {
  testWidgets('首步单独计数，保留滑动和通知冒泡', (tester) async {
    var ended = 0;
    await tester.pumpWidget(
      NotificationListener<ScrollEndNotification>(
        onNotification: (_) {
          ended++;
          return false;
        },
        child: ScrollPerformance(
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: ListView.builder(
              itemCount: 200,
              itemBuilder: (_, i) =>
                  SizedBox(height: 80, child: Text('row $i')),
            ),
          ),
        ),
      ),
    );
    await tester.drag(find.byType(ListView), const Offset(0, -440));
    await tester.pumpAndSettle();
    expect(ended, 1);
    final snapshot = AppPerformance.recorder.snapshot();
    final counters = snapshot['counters']! as Map;
    for (final key in [
      'scroll.firstDelta',
      'scroll.firstFrameCallback',
      'scroll.end',
    ]) {
      expect((counters[key] as Map?)?['total'], 1, reason: key);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
