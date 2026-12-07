import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:test/test.dart';

ChatDocument empty(String device) => ChatDocument.fromSnapshot({
  'deviceId': device,
  'nextSequence': 1,
  'rooms': [
    {'id': 'common', 'name': '通用', 'messages': <Object?>[]},
    {'id': 'private', 'name': '私人', 'messages': <Object?>[]},
  ],
});

void main() {
  test('favorites preserve original content and room preferences survive a snapshot', () {
    final doc = empty('home').send('common', {'kind': 'text', 'text': 'remember this'});
    final message = doc.messages('common').single;
    final saved = doc
        .favoriteMessage('common', '通用', message)
        .favoriteMessage('common', '通用', message)
        .setRoomPreference('common', pinned: true, title: '我的标题');
    expect(saved.favorites, hasLength(1));
    final removed = ChatDocument.fromSnapshot(saved.deleteRoomForEveryone('common').snapshot);
    expect((removed.favorites.single['message'] as Map)['text'], 'remember this');
    expect(removed.favorites.single['sourceTitle'], '通用');
    expect(removed.roomPreferences['common'], {'pinned': true, 'title': '我的标题'});
    expect(removed.removeFavorite(removed.favorites.single['id'] as String).favorites, isEmpty);
  });

  test('deleting a conversation reaches an offline copy and does not resurrect on old sync', () {
    final home = empty('home').send('common', {'kind': 'text', 'text': 'room-secret'});
    final phone = empty('phone').mergeVerifiedRoom(home, 'common');
    final deleted = phone.deleteRoomForEveryone('common');
    final receiver = home.mergeVerifiedRoom(deleted, 'common');
    expect(receiver.rooms.any((room) => room['id'] == 'common'), isFalse);
    expect(receiver.mergeVerifiedRoom(home, 'common').rooms.any((room) => room['id'] == 'common'), isFalse);
    expect(deleted.snapshot.toString(), isNot(contains('room-secret')));
    expect(receiver.deletedRooms, hasLength(1));
  });
  test('a new conversation with the same name gets a new ID and chosen device membership', () {
    final initial = empty('home').addRoom('资料', memberIds: ['office']);
    final id = initial.rooms.last['id'] as String;
    final recreated = initial.deleteRoomForEveryone(id).addRoom('资料', memberIds: ['phone']);
    expect(recreated.rooms.last['id'], isNot(id));
    expect(recreated.rooms.last['memberIds'], containsAll(['home', 'phone']));
    expect(recreated.rooms.last['memberIds'], isNot(contains('office')));
    expect(recreated.rooms.last['messages'], isEmpty);
  });
  test('a batch is one message and deleting it removes all attachment bodies', () {
    final doc = empty('home').send('common', {
      'kind': 'bundle',
      'items': [
        {'name': 'a.png', 'bytes': 'secret-image-a'},
        {'name': 'b.png', 'bytes': 'secret-image-b'},
      ],
    });
    expect(doc.messages('common'), hasLength(1));
    final deleted = doc.deleteForEveryone('common', doc.messages('common').single['id'] as String);
    expect(deleted.snapshot.toString(), isNot(contains('secret-image')));
    expect(deleted.messages('common'), isEmpty);
  });
  test('deletion from phone reaches home and office; old offline copy cannot resurrect it', () {
    final home = empty('home').send('common', {'kind': 'text', 'text': 'hello'});
    final phone = empty('phone').mergeVerifiedRoom(home, 'common');
    final deleted = phone.deleteForEveryone('common', phone.messages('common').single['id'] as String);
    final office = empty('office').mergeVerifiedRoom(deleted, 'common');
    expect(home.mergeVerifiedRoom(deleted, 'common').messages('common'), isEmpty);
    expect(office.mergeVerifiedRoom(home, 'common').messages('common'), isEmpty);
    expect(deleted.snapshot.toString(), isNot(contains('hello')));
    expect(deleted.deletions, hasLength(1));
  });

  test('deletion arrives before original message and remains after reopen', () {
    final sender = empty('home').send('common', {'kind': 'text', 'text': 'payload'});
    final deleted = sender.deleteForEveryone('common', sender.messages('common').single['id'] as String);
    final receiver = empty('phone').mergeVerifiedRoom(deleted, 'common');
    final reopened = ChatDocument.fromSnapshot(receiver.snapshot).mergeVerifiedRoom(sender, 'common');
    expect(reopened.messages('common'), isEmpty);
  });

  test('room merge cannot leak unrelated private messages or deletions', () {
    var source = empty('home').send('private', {'kind': 'text', 'text': 'secret'}).send('common', {'kind': 'text', 'text': 'shared'});
    source = source.deleteForEveryone('private', source.messages('private').single['id'] as String);
    final receiver = empty('office').mergeVerifiedRoom(source, 'common');
    expect(receiver.messages('common'), hasLength(1));
    expect(receiver.messages('private'), isEmpty);
    expect(receiver.deletions, isEmpty);
  });

  test('repeated deletion and merges are idempotent; empty snapshots never delete', () {
    final sender = empty('home').send('common', {'kind': 'text', 'text': 'shared'});
    expect(sender.mergeVerifiedRoom(empty('phone'), 'common').messages('common'), hasLength(1));
    final id = sender.messages('common').single['id'] as String;
    final deleted = sender.deleteForEveryone('common', id).deleteForEveryone('common', id);
    expect(deleted.mergeVerifiedRoom(deleted, 'common').deletions, hasLength(1));
  });

  test('old numeric IDs migrate without deleting history and snapshot copies are isolated', () {
    final document = ChatDocument.fromSnapshot({
      'deviceId': 'home',
      'nextSequence': 2,
      'rooms': [
        {
          'id': 'common',
          'name': '通用',
          'messages': [
            {'id': 1, 'kind': 'text', 'text': 'legacy'},
          ],
        },
      ],
    });
    expect(document.messages('common').single['id'], 'legacy-home-1');
    final snapshot = document.snapshot;
    (snapshot['rooms'] as List<dynamic>).clear();
    expect(document.rooms, hasLength(1));
  });
}
