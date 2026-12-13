import 'dart:async';
import 'dart:convert';

import 'package:koi_core/performance.dart';

/// 宿主提供私有存储，保留最后一份成功提交的诊断。提交不能与上报共享队列。
abstract interface class PerfStorage {
  Future<String?> read();
  Future<void> replace(String body);
}

final class PerfHistory {
  PerfHistory(this.recorder, this.storage);
  final PerfRecorder recorder;
  final PerfStorage storage;
  final _clock = Stopwatch()..start();
  int _next = 0;
  int _revision = 0;
  int _committed = 0;
  int failures = 0;
  bool _attached = false;
  Future<bool>? _active;
  void attach() {
    if (_attached) return;
    _attached = true;
    recorder.onSample = _notify;
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    if (recorder.onSample == _notify) recorder.onSample = null;
  }

  void _notify() {
    _revision++;
    if (_clock.elapsedMilliseconds >= _next && _active == null) {
      unawaited(flush());
    }
  }

  Future<bool> flush() {
    if (_revision == _committed) return Future.value(false);
    return _active ??= Future<bool>(() => _persist(_revision)).whenComplete(() {
      _active = null;
    });
  }

  Future<bool> _persist(int ticket) async {
    try {
      _next = _clock.elapsedMilliseconds + 2000;
      final snap = recorder.snapshot();
      if (snap['mode'] == 'limited') return false;
      final body = jsonEncode(snap);
      if (body.length > 131072 || body.codeUnits.any((n) => n > 127)) {
        throw const FormatException('snapshot size');
      }
      await storage.replace(body);
      _committed = ticket;
      return true;
    } catch (_) {
      failures++;
      _next = _clock.elapsedMilliseconds + 30000;
      return false;
    }
  }

  Future<Map<String, dynamic>?> previous() async {
    final body = await storage.read();
    if (body == null) return null;
    if (body.length > 131072) throw const FormatException('snapshot size');
    final data = jsonDecode(body);
    if (data is! Map<String, dynamic> ||
        data['schema'] != 1 ||
        data['total'] is! int ||
        data['details'] is! List ||
        (data['details'] as List).length > 128) {
      throw const FormatException('history schema');
    }
    return data;
  }
}
