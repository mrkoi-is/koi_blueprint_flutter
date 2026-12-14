import 'package:koi_core/perf_history.dart';

/// 对写入完成时间记账。未提交的段也占用空间和近期写额度。
final class PerfBudget {
  PerfBudget(this.nowMs);
  static const total = 8 * 1024 * 1024;
  static const second = 128 * 1024;
  static const minute = 240 * 1024;
  static const retentionMs = 7 * 24 * 3600000;
  final int nowMs;
  int _burst = 0;
  int _recent = 0;
  int _until = 0;
  void count(int atMs, int bytes) {
    final age = nowMs - atMs;
    if (age < 0 || bytes < 0) throw const PerfBackoff(60000);
    if (age < 1000) _burst += bytes;
    if (age < 60000) {
      _recent += bytes;
      if (atMs + 60000 > _until) _until = atMs + 60000;
    }
  }

  void check(int bytes) {
    if (bytes < 0 || bytes > second) throw const FormatException('segment');
    if (_recent + bytes > minute) throw PerfBackoff(_until - nowMs);
    if (_burst + bytes > second) throw const PerfBackoff(1000);
  }
}
