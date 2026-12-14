import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koi_admin_app/core/app_performance.dart';

FrameTiming frame(int start, int build, int raster) => FrameTiming(
  vsyncStart: start - 100,
  buildStart: start,
  buildFinish: start + build,
  rasterStart: start + build,
  rasterFinish: start + build + raster,
  rasterFinishWallTime: start + build + raster,
  frameNumber: start ~/ 1000,
);

int events(String name) {
  final counters = AppPerformance.recorder.snapshot()['counters']! as Map;
  return (counters[name] as Map?)?['total'] as int? ?? 0;
}

void main() {
  testWidgets('重复安装、关闭再安装时只接收当前会话的回调', (tester) async {
    expect(() => AppPerformance.beginWindow(0), throwsStateError);
    await expectLater(AppPerformance.endWindow(1, 1), throwsStateError);
    final count = events('startup.firstBuild');
    AppPerformance.install();
    expect(AppPerformance.recorder.onChange, isNotNull);
    AppPerformance.dispose();
    expect(AppPerformance.recorder.onChange, isNull);
    AppPerformance.install();
    AppPerformance.install();
    await tester.pumpWidget(const SizedBox.shrink());
    expect(events('startup.firstBuild'), count + 1);
    final old = events('lifecycle.paused');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(events('lifecycle.paused'), old + 1);
    AppPerformance.dispose();
    AppPerformance.dispose();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(Duration.zero);
    expect(events('lifecycle.paused'), old + 1);
  });

  testWidgets('120 Hz 迟到批次按构建起点切窗并分别判定 UI 和光栅', (tester) async {
    tester.view.display.refreshRate = 120;
    addTearDown(tester.view.display.resetRefreshRate);
    AppPerformance.install();
    final frames = events('frame.render');
    final report = tester.platformDispatcher.onReportTimings!;
    AppPerformance.beginWindow(100000);
    expect(() => AppPerformance.beginWindow(100000), throwsStateError);
    report([frame(20000, 18000, 18000), frame(100000, 8200, 8000)]);
    final score = AppPerformance.endWindow(200000, 3);
    report([
      frame(130000, 8500, 2000),
      frame(160000, 9000, 10000),
      frame(200000, 19000, 19000),
    ]);
    final result = await score;
    expect(result['coverage'], 'COMPLETE');
    expect(result['observed'], 3);
    expect(result['overBuild'], 2);
    expect(result['overRaster'], 1);
    expect(result['overEither'], 2);
    expect(result['overBudgetRatio'], closeTo(2 / 3, 0.00001));
    expect(events('frame.render'), frames + 5);
    AppPerformance.beginWindow(300000);
    final missing = AppPerformance.endWindow(400000, 2);
    report([frame(310000, 3000, 3000), frame(410000, 3000, 3000)]);
    expect((await missing).containsKey('overBudgetRatio'), isFalse);
    tester.view.display.refreshRate = 0;
    final unclassified = events('frame.unclassified');
    AppPerformance.beginWindow(500000);
    final unknown = AppPerformance.endWindow(600000, 1);
    report([frame(510000, 5000, 5000), frame(610000, 5000, 5000)]);
    expect((await unknown)['unknownBudget'], 1);
    expect(events('frame.unclassified'), unclassified + 2);
    AppPerformance.dispose();
    await tester.pump(Duration.zero);
  });

  testWidgets('内存压力延长降载时间，过期后只在连续稳定采样时恢复', (tester) async {
    AppPerformance.install();
    final rec = AppPerformance.recorder;
    final binding = tester.binding;
    binding.handleMemoryPressure();
    await tester.pump(const Duration(seconds: 10));
    binding.handleMemoryPressure();
    await tester.pump(const Duration(seconds: 6));
    void good(int n) {
      for (var i = 0; i < n; i++) {
        rec.observe('small', 1);
      }
    }

    good(20);
    expect(rec.snapshot()['mode'], 'limited');
    await tester.pump(const Duration(seconds: 9));
    good(8);
    expect(rec.snapshot()['mode'], 'recovering');
    good(8);
    expect(rec.snapshot()['mode'], 'normal');
    binding.handleMemoryPressure();
    AppPerformance.dispose();
    good(16);
    expect(rec.snapshot()['mode'], 'normal');
    await tester.pump(Duration.zero);
  });

  testWidgets('滑动保留首位移与完成事件，卸载后无回调残留', (tester) async {
    final before = {
      for (final key in [
        'scroll.firstDelta',
        'scroll.firstFrameCallback',
        'scroll.end',
        'scroll.noMovement',
      ])
        key: events(key),
    };
    await tester.pumpWidget(
      ScrollPerformance(
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: ListView.builder(
            itemCount: 120,
            itemBuilder: (_, i) => SizedBox(height: 72, child: Text('item $i')),
          ),
        ),
      ),
    );
    final ctx = tester.element(find.byType(ListView));
    final metrics = tester
        .state<ScrollableState>(find.byType(Scrollable))
        .position;
    ScrollStartNotification(metrics: metrics, context: ctx).dispatch(ctx);
    ScrollEndNotification(metrics: metrics, context: ctx).dispatch(ctx);
    await tester.drag(find.byType(ListView), const Offset(0, -320));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    for (final name in before.keys) {
      expect(events(name), before[name]! + 1, reason: name);
    }
  });

  testWidgets('根节点卸载会结束计分、解除挂接并停止投递', (tester) async {
    await tester.pumpWidget(const PerformanceRoot(child: SizedBox.shrink()));
    expect(AppPerformance.recorder.onChange, isNotNull);
    AppPerformance.beginWindow(10);
    final score = AppPerformance.endWindow(20, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    final result = await score;
    expect(result['coverage'], 'BLOCKED');
    expect(result['drained'], isFalse);
    expect(AppPerformance.recorder.onChange, isNull);
    expect(() => AppPerformance.beginWindow(1), throwsStateError);
    await tester.pump(Duration.zero);
  });

  testWidgets('同帧更换装配根时旧实例不能移除新实例的监听器', (tester) async {
    for (final n in [1, 2]) {
      await tester.pumpWidget(
        PerformanceRoot(key: ValueKey(n), child: const SizedBox()),
      );
      expect(AppPerformance.recorder.onChange, isNotNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    expect(AppPerformance.recorder.onChange, isNull);
    await tester.pump(Duration.zero);
  });
}
