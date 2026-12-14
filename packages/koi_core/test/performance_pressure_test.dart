import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/performance.dart';

void main() {
  test('上报积压受限，失败后最早的重试批次按次序保留', () async {
    var now = 0;
    final rec = PerfRecorder(now: () => now);
    final wait = Completer<void>();
    final batches = <List<PerfEvent>>[];
    rec.connect((batch) async {
      batches.add(batch);
      if (batches.length == 1) await wait.future;
    });
    for (var i = 0; i < 32; i++) {
      rec.observe('event$i', 1, failed: true);
      rec.observe('quiet', 1);
    }
    rec.observe('last', 1, failed: true);
    for (var i = 0; i < 32; i++) {
      rec.observe('evt$i', 1, failed: true);
      rec.observe('ok', 1);
    }
    expect(batches, hasLength(1));
    expect(rec.snapshot()['pending'], 64);
    wait.completeError(StateError('offline'));
    await Future<void>.delayed(Duration.zero);
    expect(rec.snapshot()['failures'], 1);
    expect(rec.snapshot()['pending'], 64);
    expect(rec.snapshot()['dropped'], isPositive);
    expect(await rec.flush(), isFalse);
    now = 500;
    expect(await rec.flush(), isTrue);
    expect(batches.last.first['span'], batches.first.first['span']);
    expect(batches.last, hasLength(16));
    rec.connect(null);
    expect(rec.snapshot()['pending'], 0);
  });

  test('接收端断开不会复活旧批次，钩子错误不影响业务', () async {
    final rec = PerfRecorder();
    final wait = Completer<void>();
    rec.onSample = () => throw StateError('disk full');
    rec.connect((batch) => wait.future);
    rec.observe('api', 9, failed: true);
    rec.connect(null);
    wait.completeError(StateError('disconnect'));
    await Future<void>.delayed(Duration.zero);
    expect(rec.snapshot()['pending'], 0);
    expect(rec.snapshot()['failures'], 2);
    rec.onSample = null;
    for (var i = 0; i < 42; i++) {
      rec.observe('work$i', 201);
      rec.observe('work$i', 1, failed: true);
    }
    final snapshot = rec.snapshot();
    expect(snapshot['groups'], hasLength(64));
    expect(snapshot['total'], 85);
    expect(snapshot['dropped'], isPositive);
  });

  test('帧明细保留标识与起点，构建和光栅化的峰值分别统计', () {
    final rec = PerfRecorder();
    rec.observe(
      'scroll',
      19,
      frame: 17,
      startUs: 800,
      buildUs: 19000,
      rasterUs: 1800,
      budgetMs: 16,
    );
    rec.observe(
      'scroll',
      24,
      frame: 18,
      startUs: 21000,
      buildUs: 3300,
      rasterUs: 24000,
      budgetMs: 16,
    );
    final shot = rec.snapshot();
    final counters = (shot['counters'] as Map)['scroll'] as Map;
    expect(counters['buildUs'], 22300);
    expect(counters['rasterUs'], 25800);
    expect(counters['maxBuildUs'], 19000);
    expect(counters['maxRasterUs'], 24000);
    expect(counters['slow'], 2);
    final last = (shot['recent'] as List).last as Map;
    expect(last['frame'], 18);
    expect(last['startUs'], 21000);
    expect(last['buildUs'], 3300);
    expect(last['rasterUs'], 24000);
  });

  test('拒绝倒置或重复关闭的帧窗口，缺少尾部回调不能算完整', () async {
    final window = FrameWindow(100);
    window.add(start: 130, build: 20, raster: 30, hz: 60);
    await expectLater(
      window.finish(endUs: 130, expectedFrames: 1),
      throwsStateError,
    );
    final score = await window.finish(
      endUs: 200,
      expectedFrames: 1,
      timeout: Duration.zero,
    );
    expect(score['coverage'], 'BLOCKED');
    expect(score.containsKey('overBudgetRatio'), isFalse);
    await expectLater(
      window.finish(endUs: 201, expectedFrames: 1),
      throwsStateError,
    );
  });
}
