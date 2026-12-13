import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/perf_history.dart';
import 'package:koi_core/performance.dart';

void main() {
  test('追踪标识在 Dart VM 和 JavaScript 均保留完整的 32 位随机分段', () {
    final recorder = PerfRecorder();
    final pattern = RegExp(r'^[0-9a-f]{32}$');
    for (var i = 0; i < 64; i++) {
      expect(recorder.newTraceId(), matches(pattern));
    }
    recorder.observe('startup.firstBuild', 1);
    expect(recorder.snapshot()['total'], 1);
  });

  test('持续压力期间的平稳事件不计入解除后的恢复窗口', () {
    final rec = PerfRecorder();
    rec.setPressure(true);
    for (var i = 0; i < 64; i++) {
      rec.observe('ok', 1);
    }
    rec.setPressure(false);
    for (var i = 1; i <= 16; i++) {
      rec.observe('ok', 1);
      expect(
        rec.snapshot()['mode'],
        i < 8
            ? 'limited'
            : i < 16
            ? 'recovering'
            : 'normal',
      );
    }
  });

  test('重试共用操作标识，保留不同尝试及父跨度', () async {
    final r = PerfRecorder();
    final trace = r.newTraceId();
    final parent = r.newTraceId().substring(0, 16);
    final spans = <String>{};
    for (final n in [1, 2]) {
      await r.measure<void>(
        'http.request',
        (headers) async {
          expect(headers['X-Koi-Trace'], trace);
          expect(headers['X-Koi-Attempt'], '$n');
          spans.add(headers['X-Koi-Parent']!);
        },
        trace: trace,
        parentSpan: parent,
        attempt: n,
      );
    }
    final rows = r.snapshot()['recent']! as List;
    expect(spans.length, 2);
    expect(rows.last['parentSpan'], parent);
    expect(rows.last['attempt'], 2);
    expect(rows.first['sampleReason'], 'periodic');
  });

  test('迟到帧按时间切窗，UI 与光栅分别计数且不重复计分', () async {
    final w = FrameWindow(100);
    w.add(start: 99, build: 40000, raster: 0, hz: 60);
    final result = w.finish(endUs: 300, expectedFrames: 2);
    w.add(start: 100, build: 20000, raster: 22000, hz: 60);
    w.add(start: 200, build: 4000, raster: 12000, hz: 120);
    w.add(start: 300, build: 40000, raster: 40000, hz: 60);
    final score = await result;
    expect(score['coverage'], 'COMPLETE');
    expect(score['overBuild'], 1);
    expect(score['overRaster'], 2);
    expect(score['overEither'], 2);
  });
  test('空帧、缺帧、未知刷新率、超时与重复帧均不能报零掉帧', () async {
    for (final variant in [
      'empty',
      'missing',
      'unknown',
      'timeout',
      'duplicate',
    ]) {
      final w = FrameWindow(100);
      final result = w.finish(
        endUs: 500,
        expectedFrames: variant == 'missing' ? 2 : 1,
        timeout: const Duration(milliseconds: 10),
      );
      if (variant != 'empty') {
        w.add(
          start: 200,
          build: 2000,
          raster: 3000,
          hz: variant == 'unknown' ? 0 : 60,
        );
      }
      if (variant == 'duplicate') {
        w.add(start: 200, build: 2000, raster: 3000, hz: 60);
      }
      if (variant != 'timeout') w.add(start: 500, build: 1, raster: 1, hz: 60);
      final score = await result;
      expect(score['coverage'], 'BLOCKED', reason: variant);
      expect(score.containsKey('overBudgetRatio'), false);
    }
  });

  test('异常合并且分级恢复，保留首个和最慢样本', () {
    final r = PerfRecorder();
    for (var i = 0; i < 5000; i++) {
      r.observe('api', i.toDouble(), failed: true);
    }
    final s = r.snapshot();
    expect(s['total'], 5000);
    expect(s['merged'], greaterThan(4000));
    expect(s['mode'], 'limited');
    final recent = s['recent'] as List<PerfEvent>;
    expect(recent.length, 8);
    expect(recent.last['durationMs'], 4999);
    final g = (s['groups'] as List<PerfEvent>).single;
    expect((g['first'] as PerfEvent)['durationMs'], 0);
    expect((g['worst'] as PerfEvent)['durationMs'], 4999);
    expect((s['details'] as List<PerfEvent>).length, lessThanOrEqualTo(128));
    for (var i = 0; i < 8; i++) {
      r.observe('success', 2);
    }
    expect(r.snapshot()['mode'], 'recovering');
    for (var i = 0; i < 8; i++) {
      r.observe('success', 2);
    }
    expect(r.snapshot()['mode'], 'normal');
  });
  test('断联保留本地记录并限制重试', () async {
    var now = 0;
    final r = PerfRecorder(now: () => now);
    var attempts = 0;
    r.connect((batch) async {
      if (++attempts == 1) throw StateError('offline');
    });
    final trace = await r.measure(
      'api',
      (headers) async => headers['X-Koi-Trace'],
    );
    expect(trace, hasLength(32));
    expect(await r.flush(), isFalse);
    expect(await r.flush(), isFalse);
    now = 501;
    expect(await r.flush(), isTrue);
    expect(r.snapshot()['pending'], 0);
    await expectLater(
      r.measure<int>('bad', (_) async => throw StateError('bad')),
      throwsStateError,
    );
    r.connect(null);
    r.setPressure(true);
    for (var i = 0; i < 512; i++) {
      r.observe('action$i', 1);
    }
    expect(
      (r.snapshot()['counters'] as Map<String, Map<String, num>>).length,
      lessThanOrEqualTo(64),
    );
    r.observe('/private?token=no', 1);
    expect(r.snapshot().toString(), isNot(contains('private')));
    r.observe('bad', double.nan);
    expect(r.snapshot()['dropped'], greaterThan(0));
  });

  test('历史快照合并并发提交，写入中的新记录留给下一次提交', () async {
    final recorder = PerfRecorder();
    final store = _MemoryStore();
    final history = PerfHistory(recorder, store)
      ..attach()
      ..attach();
    addTearDown(history.detach);
    expect(await history.previous(), isNull);
    expect(await history.flush(), isFalse);
    final started = Completer<void>();
    final release = Completer<void>();
    store.beforeCommit = () {
      started.complete();
      return release.future;
    };
    recorder.observe('first', 4, failed: true);
    final current = history.flush();
    await started.future;
    recorder.observe('second', 8, failed: true);
    expect(identical(current, history.flush()), isTrue);
    release.complete();
    expect(await current, isTrue);
    expect((await history.previous())?['total'], 1);
    store.beforeCommit = null;
    expect(await history.flush(), isTrue);
    expect((await history.previous())?['total'], 2);
    expect(await history.flush(), isFalse);
    history.detach();
    recorder.observe('third', 3, failed: true);
    expect(await history.flush(), isFalse);
    expect(store.writes, 2);
  });

  test('历史存储失败后仍可重试，降载期间保留最后一次成功提交', () async {
    final recorder = PerfRecorder();
    final store = _MemoryStore();
    final history = PerfHistory(recorder, store)..attach();
    addTearDown(history.detach);
    store.beforeCommit = () async => throw StateError('write failed');
    recorder.observe('api', 10, failed: true);
    expect(await history.flush(), isFalse);
    expect(history.failures, 1);
    expect(await history.previous(), isNull);
    store.beforeCommit = null;
    expect(await history.flush(), isTrue);
    recorder.setPressure(true);
    recorder.observe('critical', 300);
    expect(await history.flush(), isFalse);
    expect((await history.previous())?['total'], 1);
    recorder.setPressure(false);
    for (var i = 0; i < 16; i++) {
      recorder.observe('good', 1);
    }
    expect(await history.flush(), isTrue);
    expect((await history.previous())?['total'], 18);
    expect(store.writes, 2);
  });

  test('历史回读拒绝截断、超长、版本不符及明细过量的快照', () async {
    final store = _MemoryStore();
    final history = PerfHistory(PerfRecorder(), store);
    for (final broken in [
      '{',
      ' ' * 131073,
      '[]',
      '{"schema":2,"total":1,"details":[]}',
      '{"schema":1,"total":"1","details":[]}',
      '{"schema":1,"total":1,"details":{}}',
      jsonEncode({'schema': 1, 'total': 129, 'details': List.filled(129, 0)}),
    ]) {
      store.value = broken;
      await expectLater(history.previous(), throwsFormatException);
    }
  });
}

final class _MemoryStore implements PerfStorage {
  String? value;
  int writes = 0;
  Future<void> Function()? beforeCommit;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> replace(String body) async {
    await beforeCommit?.call();
    writes++;
    value = body;
  }
}
