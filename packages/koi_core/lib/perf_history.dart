import 'dart:async';
import 'dart:convert';

import 'package:koi_core/performance.dart';

/// 宿主提供私有存储，保留最后一份成功提交的诊断。提交不能与上报共享队列。
abstract interface class PerfStorage {
  Future<String?> read();
  Future<void> replace(String body);
}

/// 宿主可在工作线程完成编码和提交。传入独立的、有界的快照。
abstract interface class PerfBatchStorage implements PerfStorage {
  Future<int> persist(Map<String, Object> snapshot);
}

final class PerfBackoff implements Exception {
  const PerfBackoff(this.delayMs);
  final int delayMs;
}

String encodePerfHistory(Map<String, Object> snap) {
  var body = jsonEncode(snap);
  if (utf8.encode(body).length > 131072) {
    // 超长时优先保留统计、异常分组、最近上下文，显式报告删减的旧明细。
    final rows = snap['details']! as List<PerfEvent>;
    var kept = rows.length;
    while (utf8.encode(body).length > 131072 && kept > 0) {
      kept ~/= 2;
      snap['details'] = rows.skip(rows.length - kept).toList();
      snap['trimmedDetails'] = rows.length - kept;
      body = jsonEncode(snap);
    }
  }
  if (utf8.encode(body).length > 131072) {
    throw const FormatException('snapshot size');
  }
  return body;
}

final class PerfHistory {
  PerfHistory(this.recorder, this.storage);
  final PerfRecorder recorder;
  final PerfStorage storage;
  final _clock = Stopwatch()..start();
  int _next = 0;
  Timer? _trailing;
  static const _limit = 131072;
  static const _intervalMs = 2000;
  int _revision = 0;
  int _committed = 0;
  int failures = 0;
  int deferred = 0;
  int _blockedUntil = 0;
  bool _attached = false;
  Future<bool>? _active;
  void attach() {
    if (_attached) return;
    _attached = true;
    recorder.onChange = _notify;
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    _cancelTimer();
    if (recorder.onChange == _notify) recorder.onChange = null;
  }

  void _notify() {
    _revision++;
    if (_trailing == null && _active == null) _schedule();
  }

  void _cancelTimer() {
    _trailing?.cancel();
    _trailing = null;
  }

  void _schedule() {
    if (!_attached ||
        _revision == _committed ||
        recorder.limited ||
        _trailing != null ||
        _active != null) {
      return;
    }
    final wait = _next - _clock.elapsedMilliseconds;
    if (wait <= 0) {
      unawaited(flush());
      return;
    }
    // 只为尚未写入的版本排一个尾部任务。没有新记录时永不定时轮询。
    _trailing = Timer(Duration(milliseconds: wait), () {
      _trailing = null;
      if (_attached && !recorder.limited) unawaited(flush());
    });
  }

  Future<bool> flush() {
    if (_active case final Future<bool> writing) return writing;
    if (_clock.elapsedMilliseconds < _blockedUntil ||
        _revision == _committed ||
        recorder.limited) {
      return Future.value(false);
    }
    _cancelTimer();
    var success = false;
    return _active ??= Future<bool>(() => _persist(_revision))
        .then((ok) => success = ok)
        .whenComplete(() {
          _active = null;
          // 失败后由下一条事件按退避策略唤醒，避免永久故障空转。
          if (success || _blockedUntil > _clock.elapsedMilliseconds) {
            _schedule();
          }
        });
  }

  /// 退出时等待调用时已经观察到的版本。普通并发刷新仍共享当前写任务。
  Future<bool> drain() async {
    final requested = _revision;
    while (_committed < requested) {
      if (!await flush()) return false;
    }
    return true;
  }

  Future<int> _write(Map<String, Object> snapshot) async {
    final body = encodePerfHistory(snapshot);
    await storage.replace(body);
    return utf8.encode(body).length;
  }

  Future<bool> _persist(int ticket) async {
    try {
      if (recorder.limited) return false;
      final snap = recorder.snapshot();
      final target = storage;
      final bytes = target is PerfBatchStorage
          ? await target.persist(snap)
          : await _write(snap);
      // 普通快照每两秒最多一次，大快照把持续写入目标限制到约 4 KiB/s。
      // 暂停、手动刷新与退出可以提前写入。
      final resourceMs = (bytes * 1000 + 4095) ~/ 4096;
      _next =
          _clock.elapsedMilliseconds +
          (resourceMs > _intervalMs ? resourceMs : _intervalMs);

      _committed = ticket;
      return true;
    } on PerfBackoff catch (e) {
      deferred++;
      _next = _blockedUntil =
          _clock.elapsedMilliseconds + e.delayMs.clamp(1, 60000);
      return false;
    } catch (_) {
      failures++;
      _next = _clock.elapsedMilliseconds + 30000;
      return false;
    }
  }

  Future<Map<String, dynamic>?> previous() async {
    final body = await storage.read();
    if (body == null) return null;
    if (body.length > _limit || utf8.encode(body).length > _limit) {
      throw const FormatException('snapshot size');
    }
    final data = jsonDecode(body);
    if (data is! Map<String, dynamic> || !_valid(data)) {
      throw const FormatException('history schema');
    }
    return data;
  }

  static final _trace = RegExp(r'^[0-9a-f]{32}$');
  static final _span = RegExp(r'^[0-9a-f]{16}$');
  static final _key = RegExp(r'^[A-Za-z][A-Za-z0-9_.-]{0,63}$');
  static bool _count(Object? n) => n is int && n >= 0;
  static bool _number(Object? n) => n is num && n.isFinite && n >= 0;
  static bool _match(Object? value, RegExp re) =>
      value is String && re.hasMatch(value);
  static bool _event(Object? e) =>
      e is Map &&
      e['schema'] == 1 &&
      _match(e['action'], _key) &&
      _match(e['id'], _trace) &&
      _match(e['span'], _span) &&
      (!e.containsKey('parentSpan') || _match(e['parentSpan'], _span)) &&
      _number(e['durationMs']) &&
      _count(e['atMs']) &&
      e['attempt'] is int &&
      (e['attempt'] as int) >= 1 &&
      (e['attempt'] as int) <= 999 &&
      (e['outcome'] == 'ok' || e['outcome'] == 'failed');
  static bool _valid(Map<String, dynamic> data) {
    final details = data['details'],
        recent = data['recent'],
        groups = data['groups'],
        stats = data['counters'];
    if (data['schema'] is! int ||
        data['schema'] != 1 ||
        !_count(data['total']) ||
        !PerfMode.values.any((m) => m.name == data['mode']) ||
        details is! List ||
        details.length > 128 ||
        !details.every(_event) ||
        recent is! List ||
        recent.length > 8 ||
        !recent.every(_event) ||
        groups is! List ||
        groups.length > 64 ||
        stats is! Map ||
        stats.length > 64) {
      return false;
    }
    for (final g in groups) {
      if (g is! Map ||
          !_count(g['total']) ||
          g['total'] == 0 ||
          !_event(g['first']) ||
          !_event(g['worst'])) {
        return false;
      }
    }
    var total = 0;
    for (final entry in stats.entries) {
      final row = entry.value;
      if (!_match(entry.key, _key) ||
          row is! Map ||
          !_count(row['total']) ||
          !_count(row['failed']) ||
          !_count(row['slow']) ||
          !_number(row['sumMs']) ||
          !_number(row['maxMs'])) {
        return false;
      }
      final n = row['total'] as int;
      if ((row['failed'] as int) > n || (row['slow'] as int) > n) return false;
      total += n;
    }
    return total == data['total'] &&
        details.length <= total &&
        recent.length <= total;
  }
}
