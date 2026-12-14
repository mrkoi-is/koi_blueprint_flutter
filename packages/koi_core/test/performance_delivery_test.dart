import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/perf_history.dart';
import 'package:koi_core/performance.dart';

class _Storage implements PerfStorage {
  String? data;
  final started = Completer<void>();
  Completer<void>? hold;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> replace(String body) async {
    if (!started.isCompleted) started.complete();
    await hold?.future;
    data = body;
  }
}

void main() {
  test('仅有统计变化也需要在暂停时落盘', () async {
    final rec = PerfRecorder();
    final history = PerfHistory(rec, _Storage())..attach();
    rec.observe('first', 0);
    await history.flush();
    for (var i = 0; i < 14; i++) {
      rec.observe('load', 1);
    }
    rec.observe('lifecycle.paused', 0);
    history.detach();
    expect(await history.flush(), isTrue);
    final previous = await history.previous();
    expect(previous?['total'], 16);
    expect(previous?['details'], hasLength(1));
  });
  test('进行中的写入不能吞掉最新刷新', () async {
    final rec = PerfRecorder();
    final store = _Storage()..hold = Completer<void>();
    final history = PerfHistory(rec, store)..attach();
    rec.observe('first', 0);
    await store.started.future;
    rec.observe('last', 1, failed: true);
    history.detach();
    final closing = history.drain();
    store.hold!.complete();
    expect(await closing, isTrue);
    expect((await history.previous())?['total'], 2);
  });
  testWidgets('离线后无需新请求也能重试，断开记录丢弃', (tester) async {
    var now = 0;
    final rec = PerfRecorder(now: () => now);
    final calls = <String>[];
    rec.connect((batch) async {
      calls.add(batch.first['span']! as String);
      if (calls.length == 1) throw StateError('offline');
    });
    try {
      rec.observe('bad', 0, failed: true);
      await tester.pump();
      now = 499;
      await tester.pump(const Duration(milliseconds: 499));
      expect(calls, hasLength(1));
      now++;
      await tester.pump(const Duration(milliseconds: 1));
      expect(calls, hasLength(2));
      expect(calls.first, calls.last);
      expect(rec.snapshot()['pending'], 0);
      rec.observe('next', 0);
      expect(rec.snapshot()['pending'], 1);
      rec.connect(null);
      expect(rec.snapshot()['dropped'], 1);
    } finally {
      rec.connect(null);
    }
  });
  test('显式断开计入等待队列损失', () {
    final rec = PerfRecorder()..connect((_) async {});
    rec.observe('sample', 1);
    rec.connect(null);
    expect(rec.snapshot()['pending'], 0);
    expect(rec.snapshot()['dropped'], 1);
  });

  test('统计通知出错仍保留样本；旧发送完成不得更改新发送状态', () async {
    final rec = PerfRecorder();
    final first = Completer<void>();
    final second = Completer<void>();
    rec.onChange = () => throw StateError('disk');
    rec.connect((_) => first.future);
    rec.observe('first', 0, failed: true);
    rec.onChange = null;
    rec.connect((_) => second.future);
    rec.observe('second', 0, failed: true);
    first.complete();
    await Future<void>.delayed(Duration.zero);
    expect(rec.snapshot()['unconfirmed'], 1);
    expect(rec.snapshot()['failures'], 1);
    expect(await rec.flush(), isFalse);
    second.complete();
    await Future<void>.delayed(Duration.zero);
    rec.connect(null);
    expect(rec.snapshot()['unconfirmed'], 1);
  });

  testWidgets('压力解除后自动补发；断开取消重试计时', (tester) async {
    var now = 0;
    final rec = PerfRecorder(now: () => now);
    var attempts = 0;
    rec.connect((_) async {
      attempts++;
      if (attempts == 1) throw StateError('offline');
    });
    rec.observe('first', 0, failed: true);
    await tester.pump();
    rec.setPressure(true);
    now = 1000;
    await tester.pump(const Duration(seconds: 1));
    expect(attempts, 1);
    rec.setPressure(false);
    for (var i = 0; i < 16; i++) {
      rec.observe('ok', 0);
    }
    now = 2000;
    await tester.pump(const Duration(seconds: 1));
    expect(attempts, 2);
    expect(rec.snapshot()['pending'], 0);
    rec.connect(null);
  });
}
