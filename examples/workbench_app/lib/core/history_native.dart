import 'dart:convert';
import 'dart:developer' show Timeline;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:koi_core/perf_budget.dart';
import 'package:koi_core/perf_history.dart';
import 'package:path_provider/path_provider.dart';

/// 宿主仅解析应用目录。编码、配额核对及文件操作均离开 UI isolate。
final class AppHistoryStore implements PerfBatchStorage {
  AppHistoryStore([this.directory]);
  final Directory? directory;
  Future<String> _root() async =>
      (directory ?? await getApplicationSupportDirectory()).path;

  @override
  Future<int> persist(Map<String, Object> snapshot) async {
    final root = await _root();
    return Isolate.run(
      () => _Journal(root).commit(encodePerfHistory(snapshot)),
    );
  }

  @override
  Future<void> replace(String body) async {
    final root = await _root();
    await Isolate.run(() => _Journal(root).commit(body));
  }

  Future<List<String>> page({int offset = 0, int limit = 4}) async {
    if (offset < 0 || limit < 1 || limit > 8) throw RangeError('page');
    final root = await _root();
    return Isolate.run(() => _Journal(root).readPage(offset, limit));
  }

  @override
  Future<String?> read() async => (await page(limit: 1)).firstOrNull;
}

final class _Journal {
  _Journal(this.root);
  final String root;
  Directory get folder => Directory('$root/koi_performance_v2');

  // 同一进程的文件锁可能共享，先以独占创建串行化多个引擎。
  Future<int> commit(String body) async {
    final data = utf8.encode(body);
    if (data.length > PerfBudget.second) throw const FormatException('segment');
    folder.createSync(recursive: true);
    final local = File('${folder.path}/$pid.busy');
    for (var i = 0; ; i++) {
      try {
        local.createSync(exclusive: true);
        break;
      } on PathExistsException {
        if (i >= 40) throw const PerfBackoff(1000);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
    try {
      final mutex = File('${folder.path}/journal.lock')
          .openSync(mode: FileMode.append);
      try {
        try {
          mutex.lockSync();
        } on FileSystemException {
          throw const PerfBackoff(1000);
        }
        return _append(data);
      } finally {
        mutex.closeSync();
      }
    } finally {
      local.deleteSync();
    }
  }

  List<File> _files() =>
      folder
          .listSync(followLinks: false)
          .whereType<File>()
          .where((f) => f.path.endsWith('.json') || f.path.endsWith('.next'))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path));

  int get _now => DateTime.now().millisecondsSinceEpoch;
  int get _ticks => Timeline.now ~/ 1000;
  File get _legacy => File('$root/koi_performance_v1.json');

  int _append(List<int> data) {
    final now = _now, ticks = _ticks;
    final records = _files();
    final budget = PerfBudget(ticks);
    var used = data.length + (_legacy.existsSync() ? _legacy.lengthSync() : 0);
    final removable = <File>[];
    for (final f in records) {
      final size = f.lengthSync();
      used += size;
      final parts = f.uri.pathSegments.last.split('.');
      final wall = int.tryParse(parts.first) ?? now;
      final committed = parts.last == 'json' && parts.length == 5;
      final at = committed ? int.tryParse(parts[1]) : null;
      final wallAge =
          now -
          (committed ? wall : f.lastModifiedSync().millisecondsSinceEpoch);
      // 设备重启或时钟发生跳变时，待本次启动的窗口结束再恢复。
      final sameClock =
          at != null && ticks >= at && ((ticks - at) - wallAge).abs() < 1000;
      if (!sameClock && (ticks < 60000 || wallAge < 0)) {
        throw const PerfBackoff(60000);
      }
      final age = sameClock ? ticks - at : wallAge;
      if (age < 60000) {
        budget.count(ticks - age, size);
      } else {
        removable.add(f);
      }
    }
    budget.check(data.length);
    var remaining = records.length;
    for (final f in removable.reversed) {
      if (used > PerfBudget.total ||
          remaining >= 96 ||
          f.path.endsWith('.next') ||
          now - f.lastModifiedSync().millisecondsSinceEpoch >=
              PerfBudget.retentionMs) {
        used -= f.lengthSync();
        f.deleteSync();
        remaining--;
      }
    }
    if (used > PerfBudget.total || remaining >= 96) {
      throw const PerfBackoff(60000);
    }
    final id = Random.secure().nextInt(1 << 31);
    final stage = File('${folder.path}/$now.$pid.$id.next');
    stage.createSync(exclusive: true);
    stage.writeAsBytesSync(data, flush: true);
    stage.renameSync('${folder.path}/$_now.$_ticks.$pid.$id.json');
    return data.length;
  }

  List<String> readPage(int offset, int count) {
    final files = folder.existsSync() ? _files() : <File>[];
    final selected = files.where((f) => f.path.endsWith('.json'));
    final candidates = selected.isEmpty && _legacy.existsSync()
        ? [_legacy]
        : selected;
    final result = <String>[];
    for (final f
        in candidates
            .where(
              (f) =>
                  _now - f.lastModifiedSync().millisecondsSinceEpoch <
                  PerfBudget.retentionMs,
            )
            .skip(offset)
            .take(count)) {
      if (f.lengthSync() > PerfBudget.second) {
        throw const FormatException('history size');
      }
      result.add(f.readAsStringSync());
    }
    return result;
  }
}
