import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:koi_core/perf_budget.dart';
import 'package:koi_core/perf_history.dart';
import 'package:web/web.dart' as web;

final class AppHistoryStore implements PerfBatchStorage {
  int _revision = 0;

  @override
  Future<int> persist(Map<String, Object> snapshot) async {
    final ticket = ++_revision;
    final value = await _encode(snapshot);
    if (ticket != _revision) throw StateError('obsolete batch');
    await _access(value, 0, ticket);
    return utf8.encode(value).length;
  }

  // Worker 只接受结构化数据，策略禁止创建时按明细分片。
  Future<String> _encode(Map<String, Object> data) async {
    web.Worker? worker;
    String? url;
    try {
      final source = 'onmessage=e=>postMessage(JSON.stringify(e.data))'.toJS;
      url = web.URL.createObjectURL(
        web.Blob([source].toJS, web.BlobPropertyBag(type: 'text/javascript')),
      );
      final result = Completer<String>();
      worker = web.Worker(url.toJS);
      worker.onmessage = ((web.MessageEvent event) {
        if (!result.isCompleted) {
          result.complete((event.data as JSString).toDart);
        }
      }).toJS;
      worker.onerror = ((web.Event e) {
        e.preventDefault();
        if (!result.isCompleted) result.completeError(StateError('worker'));
      }).toJS;
      worker.postMessage(data.jsify());
      final body = await result.future.timeout(const Duration(seconds: 2));
      if (utf8.encode(body).length <= 120 * 1024) return body;
    } catch (_) {
      // 禁用 Worker 的 Web 宿主保留离线诊断。
    } finally {
      worker?.terminate();
      if (url != null) web.URL.revokeObjectURL(url);
    }
    final rows = data['details']! as List<Object>;
    final header = jsonEncode({...data}..remove('details'));
    final parts = <String>[];
    for (var i = 0; i < rows.length; i += 8) {
      await Future<void>.delayed(Duration.zero);
      parts.addAll(rows.skip(i).take(8).map(jsonEncode));
    }
    var trimmed = 0;
    while (true) {
      final body =
          '${header.substring(0, header.length - 1)},"trimmedDetails":$trimmed,"details":[${parts.skip(trimmed).join(',')}]}';
      if (utf8.encode(body).length <= 120 * 1024) return body;
      if (trimmed == rows.length) throw const FormatException('size');
      trimmed += (rows.length - trimmed + 1) ~/ 2;
    }
  }

  @override
  Future<String?> read() => _access(null, 0, 0);
  Future<List<String>> page({int offset = 0, int limit = 4}) async {
    if (offset < 0 || limit < 1 || limit > 8) throw RangeError('page');
    final rows = <String>[];
    for (var i = 0; i < limit; i++) {
      final row = await _access(null, offset + i, 0);
      if (row == null) break;
      rows.add(row);
    }
    return rows;
  }

  @override
  Future<void> replace(String body) async {
    await _access(body, 0, ++_revision);
  }

  Future<String?> _access(String? value, int offset, int ticket) {
    final done = Completer<String?>();
    void fail(web.Event _) {
      if (!done.isCompleted) {
        done.completeError(StateError('storage unavailable'));
      }
    }

    final req = web.window.indexedDB.open('koi.performance.v1', 1);
    req.onblocked = fail.toJS;
    req.onerror = fail.toJS;
    req.onupgradeneeded = ((web.Event _) {
      (req.result as web.IDBDatabase).createObjectStore('recent');
    }).toJS;
    req.onsuccess = ((web.Event _) {
      final db = req.result as web.IDBDatabase;
      try {
        if (done.isCompleted) return;
        final tx = db.transaction(
          'recent'.toJS,
          value == null ? 'readonly' : 'readwrite',
        );
        final store = tx.objectStore('recent');
        final op = store.get('journal2'.toJS);
        String? result;
        tx.onabort = fail.toJS;
        tx.oncomplete = ((web.Event _) {
          if (!done.isCompleted) done.complete(result);
        }).toJS;
        op.onsuccess = ((web.Event _) {
          try {
            final raw = (op.result as JSString?)?.toDart;
            final entries = raw == null ? <dynamic>[] : jsonDecode(raw) as List;
            final now = DateTime.now().millisecondsSinceEpoch;
            final valid = entries
                .where((e) => now - (e[0] as int) < PerfBudget.retentionMs)
                .toList();
            if (value == null) {
              if (offset >= valid.length &&
                  (entries.isNotEmpty || offset != 0)) {
                return;
              }
              final key = entries.isEmpty ? 'last' : valid[offset][1] as String;
              final read = store.get(key.toJS);
              read.onsuccess = ((web.Event _) {
                final body = read.result;
                if (body != null && !body.isA<JSString>()) {
                  if (!done.isCompleted) {
                    done.completeError(const FormatException('history type'));
                  }
                } else {
                  result = (body as JSString?)?.toDart;
                }
              }).toJS;
              return;
            }
            if (ticket != _revision) throw StateError('stale batch');
            final budget = PerfBudget(now);
            for (final e in entries) {
              budget.count(e[0] as int, e[2] as int);
            }
            final bytes = utf8.encode(value).length;
            final seq = entries.isEmpty ? 1 : (entries.first[3] as int) + 1;
            final key = 'segment-$seq';
            final next = <dynamic>[
              [now, key, 0, seq],
              ...valid.take(47),
            ];
            final cost = bytes + utf8.encode(jsonEncode(next)).length + 64;
            budget.check(cost);
            next[0][2] = cost;
            for (final e in entries.skip(next.length - 1)) {
              if (now - (e[0] as int) < 60000) throw const PerfBackoff(60000);
              store.delete((e[1] as String).toJS);
            }
            store.put(value.toJS, key.toJS);
            store.put(jsonEncode(next).toJS, 'journal2'.toJS);
          } catch (e) {
            if (!done.isCompleted) done.completeError(e);
            tx.abort();
          }
        }).toJS;
      } catch (error) {
        if (!done.isCompleted) done.completeError(error);
      } finally {
        db.close();
      }
    }).toJS;
    return done.future;
  }
}
