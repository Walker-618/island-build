import 'dart:async';

import 'package:lanchat_sync_core/lanchat_sync_core.dart';

import 'local_settings.dart';
import 'attachment_files.dart';

class AttachmentAutoSave {
  final DeviceSession session;
  final LocalSettings settings;
  final void Function() onError;
  final Set<String> _saved = {};
  final List<StreamSubscription<void>> _subscriptions = [];
  Timer? _timer;
  bool _closed = false;
  bool _running = false;
  bool _again = false;
  AttachmentAutoSave(this.session, this.settings, {required this.onError}) {
    _subscriptions.add(session.changes.listen((_) => _schedule()));
    _subscriptions.add(session.attachmentChanges.listen((_) => _schedule()));
    _schedule();
  }

  void _schedule() {
    if (_closed || _timer != null) return;
    _timer = Timer(const Duration(milliseconds: 400), () {
      _timer = null;
      unawaited(_save());
    });
  }

  Future<void> flush() async {
    while (_running) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await _save();
  }

  Future<void> _save() async {
    if (_closed) return;
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    try {
      for (final room in session.document.rooms.toList()) {
        for (final message in session.document.messages(room['id'] as String)) {
          final author = (message['_proof'] as Map<String, dynamic>?)?['author'];
          if (author == null || author == session.deviceId) continue;
          for (final item in SecureReplica.attachmentItems(message)) {
            if (_closed) return;
            final ref = AttachmentRef.fromItem(item);
            final id = attachmentFileId(item);
            if (_saved.contains(id) || (ref != null && !session.attachments.has(ref))) continue;
            await savedAttachment(item, session, settings);
            _saved.add(id);
          }
        }
      }
    } catch (_) {
      if (!_closed) {
        onError();
        _timer?.cancel();
        _timer = Timer(const Duration(seconds: 30), () {
          _timer = null;
          unawaited(_save());
        });
      }
    } finally {
      _running = false;
      if (_again) {
        _again = false;
        _schedule();
      }
    }
  }

  Future<void> close() async {
    _closed = true;
    _timer?.cancel();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    while (_running) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}
