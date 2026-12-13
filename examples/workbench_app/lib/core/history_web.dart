import 'dart:async';
import 'dart:js_interop';

import 'package:koi_core/perf_history.dart';
import 'package:web/web.dart' as web;

final class AppHistoryStore implements PerfStorage {
  @override
  Future<String?> read() => _access(null);
  @override
  Future<void> replace(String body) async {
    await _access(body);
  }

  Future<String?> _access(String? value) {
    final done = Completer<String?>();
    void fail(web.Event _) {
      if (!done.isCompleted) {
        done.completeError(StateError('diagnostic storage unavailable'));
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
        final op = value == null
            ? store.get('last'.toJS)
            : store.put(value.toJS, 'last'.toJS);
        tx.onabort = fail.toJS;
        tx.oncomplete = ((web.Event _) {
          if (done.isCompleted) return;
          final result = op.result;
          if (value == null && result != null && !result.isA<JSString>()) {
            done.completeError(const FormatException('history type'));
          } else {
            done.complete(value == null ? (result as JSString?)?.toDart : null);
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
