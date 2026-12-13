import 'dart:io';

import 'package:koi_core/perf_history.dart';
import 'package:path_provider/path_provider.dart';

/// 与业务数据库分开。本进程同一时刻只提交一份快照。
final class AppHistoryStore implements PerfStorage {
  AppHistoryStore([this.directory]);
  final Directory? directory;
  Future<File> _target() async {
    final dir = directory ?? await getApplicationSupportDirectory();
    return File.fromUri(dir.uri.resolve('koi_performance_v1.json'));
  }

  @override
  Future<String?> read() async {
    final target = await _target();
    if (!await target.exists()) return null;
    if (await target.length() > 131072) {
      throw const FormatException('history size');
    }
    return target.readAsString();
  }

  @override
  Future<void> replace(String body) async {
    final target = await _target();
    await target.parent.create(recursive: true);
    final stage = File('${target.path}.$pid.next');
    try {
      await stage.writeAsString(body, flush: true);
      await stage.rename(target.path);
    } finally {
      if (await stage.exists()) await stage.delete();
    }
  }
}
