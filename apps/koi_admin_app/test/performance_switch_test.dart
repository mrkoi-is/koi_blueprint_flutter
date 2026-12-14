import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koi_admin_app/core/app_performance.dart';

void main() {
  testWidgets('开关严格控制默认挂接且保留应用子树', (tester) async {
    const enabled = bool.fromEnvironment(
      'KOI_PERFORMANCE_ENABLED',
      defaultValue: true,
    );
    await tester.pumpWidget(
      const PerformanceRoot(child: SizedBox(key: ValueKey('alive'))),
    );
    expect(find.byKey(const ValueKey('alive')), findsOneWidget);
    expect(
      find.byType(ScrollPerformance),
      enabled ? findsOneWidget : findsNothing,
    );
    final rec = AppPerformance.recorder;
    expect(rec.onChange != null, enabled);
    final n = rec.snapshot()['total']! as int;
    rec.observe('switch.test', 1);
    expect(rec.snapshot()['total'], n + (enabled ? 1 : 0));
    if (!enabled) expect(() => AppPerformance.beginWindow(0), throwsStateError);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(rec.onChange, isNull);
    await tester.pump(Duration.zero);
  });
}
