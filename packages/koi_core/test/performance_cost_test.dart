import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/perf_history.dart';
import 'package:koi_core/performance.dart';

class _Store implements PerfStorage {
  String? value;
  int writes = 0;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> replace(String body) async {
    writes++;
    value = body;
  }
}

void main() {
  testWidgets('稀疏事件在节流结束时保存，不依赖下一个事件或退出', (tester) async {
    final rec = PerfRecorder();
    final store = _Store();
    final history = PerfHistory(rec, store)..attach();
    addTearDown(history.detach);
    rec.observe('start', 1);
    await tester.pump(Duration.zero);
    expect(store.writes, 1);
    rec.observe('last', 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect((await history.previous())?['total'], 2);
    expect(store.writes, 2);
  });
  test('记录完全合法的极端输入时仍在 128 KiB 内保留统计', () async {
    final rec = PerfRecorder();
    final store = _Store();
    final history = PerfHistory(rec, store)..attach();
    addTearDown(history.detach);
    final trace = rec.newTraceId();
    for (var i = 0; i < 130; i++) {
      for (final failed in [true, false]) {
        rec.observe(
          'x${(i % 63).toString().padLeft(2, '0')}${'a' * 61}',
          123456789.123456,
          trace: trace,
          parentSpan: trace.substring(0, 16),
          attempt: 999,
          frame: 999999999999,
          startUs: 999999999999,
          buildUs: 999999999999,
          rasterUs: 999999999999,
          failed: failed,
          budgetMs: double.infinity,
        );
      }
    }
    expect(await history.drain(), isTrue);
    expect(store.value!.length, lessThanOrEqualTo(131072));
    final prev = (await history.previous())!;
    expect(prev['total'], 260);
    expect(prev['groups'], hasLength(63));
    expect(prev['counters'], hasLength(63));
  });
  test('仅修改最近明细或总计的损坏历史不能读成成功', () async {
    final rec = PerfRecorder()..observe('ok', 1);
    final store = _Store();
    final history = PerfHistory(rec, store);
    for (final patch in [
      {'total': -1},
      {'total': 0},
      {
        'details': [null],
      },
      {'recent': List.filled(9, <String, Object>{})},
      {
        'groups': [<String, Object>{}],
      },
      {
        'counters': {
          'ok': {'total': 999},
        },
      },
    ]) {
      store.value = jsonEncode({...rec.snapshot(), ...patch});
      await expectLater(
        history.previous(),
        throwsFormatException,
        reason: '$patch',
      );
    }
  });
  test('延迟物化不改变时间、标识或历史上下文', () {
    var tick = 0;
    final rec = PerfRecorder(now: () => tick++);
    rec.observe('first', 1);
    rec.observe('second', 1);
    final original = (rec.snapshot()['recent'] as List).last as Map;
    rec.observe('bad', 2, failed: true);
    final details = rec.snapshot()['details'] as List;
    expect(details, hasLength(3));
    expect(details[1], equals(original));
    expect(original['atMs'], 1);
    expect(() => original['durationMs'] = 99, throwsUnsupportedError);
  });
  test('首条异常后续为正常事件时保留前后上下文且不重复发送', () {
    final rec = PerfRecorder();
    for (var i = 0; i < 11; i++) {
      rec.observe('s$i', 1);
    }
    rec.observe('error', 1, failed: true);
    for (var i = 0; i < 5; i++) {
      rec.observe('t$i', 1);
    }
    final rows = rec.snapshot()['details'] as List<PerfEvent>;
    expect(rows.map((e) => e['span']).toSet(), hasLength(rows.length));
    expect(rows.where((e) => e['sampleReason'] == 'context'), hasLength(4));
    expect(rows.where((e) => e['action'] == 's3'), hasLength(1));
  });

  testWidgets('连续写入按快照字节限流，卸载后取消待写定时器', (tester) async {
    final recorder = PerfRecorder();
    final store = _Store();
    final history = PerfHistory(recorder, store)..attach();
    for (var i = 0; i < 2400; i++) {
      recorder.observe(
        'frames',
        1,
        frame: i,
        startUs: i * 16667,
        buildUs: 1000,
        rasterUs: 2000,
      );
    }
    await tester.pump(Duration.zero);
    expect(store.writes, 1);
    final bytes = store.value!.length;
    expect(bytes, greaterThan(16384));
    recorder.observe('last', 1);
    await tester.pump(const Duration(seconds: 3));
    expect(store.writes, 1);
    await tester.pump(Duration(milliseconds: (bytes / 4096 * 1000).ceil()));
    expect(store.writes, 2);
    expect((await history.previous())?['total'], 2401);
    recorder.observe('after', 1);
    history.detach();
    await tester.pump(const Duration(minutes: 1));
    expect(store.writes, 2);
  });
  test('关闭采集后不分配样本，不挂接发送器，也不吞掉业务错误', () async {
    final recorder = PerfRecorder(enabled: false);
    var calls = 0;
    recorder.connect((_) async {
      calls++;
    });
    recorder.observe('failure', 1, failed: true);
    await expectLater(
      recorder.measure<void>('app.request', (headers) async {
        expect(headers['X-Koi-Trace'], hasLength(32));
        throw StateError('domain');
      }),
      throwsStateError,
    );
    expect(recorder.snapshot()['total'], 0);
    expect(recorder.snapshot()['pending'], 0);
    expect(calls, 0);
    expect(() => FrameSession(recorder).begin(10), throwsStateError);
  });
  test('异常刷新率不能生成可用的帧预算，也不污染正常计数', () async {
    final recorder = PerfRecorder();
    final session = FrameSession(recorder)..begin(100);
    final report = session.finish(200, 1, () {});
    session.record(
      start: 100,
      build: 8000,
      raster: 1,
      hz: double.infinity,
      frame: 1,
    );
    session.record(start: 200, build: 1, raster: 1, hz: 60, frame: 2);
    expect((await report)['coverage'], 'BLOCKED');
    final stats = recorder.snapshot()['counters'] as Map;
    expect((stats['frame.render'] as Map)['total'], 1);
    expect((stats['frame.unclassified'] as Map)['total'], 1);
  });
}
