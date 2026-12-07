import 'dart:async';

import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:test/test.dart';

// Test-only verifier. These tests exercise policy/merge behavior, not crypto.
Future<bool> acceptFixture(Envelope envelope) async => envelope.signature.single == 7;

Envelope message({String room = 'common', String author = 'home', int sequence = 1, int epoch = 1, int body = 1, int signature = 7}) =>
    Envelope(roomId: room, authorId: author, sequence: sequence, epoch: epoch, encryptedBody: [body], signature: [signature]);

RoomGrant grant({
  String room = 'common',
  int generation = 1,
  Set<String> members = const {'home', 'phone', 'office'},
  Set<int> epochs = const {1},
  Map<String, Set<int>> overrides = const {},
}) => RoomGrant(roomId: room, generation: generation, readableEpochsByDevice: {for (final member in members) member: overrides[member] ?? epochs});

MessageJournal journal(String local) => MessageJournal(localDeviceId: local, verify: acceptFixture)..applyVerifiedGrant(grant());

void main() {
  test('phone carries original home message to office without changing identity', () async {
    final phone = journal('phone');
    final office = journal('office');
    final original = message();
    await phone.receive(authenticatedPeerId: 'home', envelope: original);
    final forwarded = phone.missingFor(authenticatedPeerId: 'office', roomId: 'common', remoteIds: {});
    await office.receive(authenticatedPeerId: 'phone', envelope: forwarded.single);
    expect(office.messages.single.id, original.id);
    expect(office.messages.single.authorId, 'home');
  });

  test('repeated connections and parallel arrivals do not duplicate history', () async {
    final phone = journal('phone');
    final outcomes = await Future.wait(List.generate(10, (_) => phone.receive(authenticatedPeerId: 'home', envelope: message())));
    expect(outcomes.where((result) => result == MergeResult.inserted), hasLength(1));
    expect(phone.messages, hasLength(1));
  });

  test('empty newly installed phone requests replay without erasing source', () async {
    final home = journal('home');
    await home.receive(authenticatedPeerId: 'home', envelope: message());
    expect(home.missingFor(authenticatedPeerId: 'phone', roomId: 'common', remoteIds: {}), hasLength(1));
    expect(home.messages, hasLength(1));
  });

  test('private room is not exposed to office even though phone is trusted', () async {
    final phone = journal('phone')..applyVerifiedGrant(grant(room: 'private', members: {'home', 'phone'}));
    await phone.receive(
      authenticatedPeerId: 'home',
      envelope: message(room: 'private'),
    );
    expect(() => phone.missingFor(authenticatedPeerId: 'office', roomId: 'private', remoteIds: {}), throwsA(isA<SyncRejected>()));
    expect(phone.missingFor(authenticatedPeerId: 'office', roomId: 'common', remoteIds: {}), isEmpty);
  });

  test('unpaired room peer cannot inject a message', () async {
    final phone = journal('phone');
    await expectLater(phone.receive(authenticatedPeerId: 'stranger', envelope: message()), throwsA(isA<SyncRejected>()));
    expect(phone.messages, isEmpty);
  });

  test('invalid original signature is rejected before storage', () async {
    final phone = journal('phone');
    await expectLater(phone.receive(authenticatedPeerId: 'home', envelope: message(signature: 8)), throwsA(isA<SyncRejected>()));
    expect(phone.messages, isEmpty);
  });

  test('same identity with different content fails instead of overwriting', () async {
    final phone = journal('phone');
    await phone.receive(authenticatedPeerId: 'home', envelope: message());
    await expectLater(phone.receive(authenticatedPeerId: 'home', envelope: message(body: 2)), throwsA(isA<SyncRejected>()));
    expect(phone.messages.single.encryptedBody, [1]);
  });

  test('gaps are filled regardless of arrival order', () async {
    final phone = journal('phone');
    for (final sequence in [4, 1, 3, 2]) {
      await phone.receive(
        authenticatedPeerId: 'home',
        envelope: message(sequence: sequence),
      );
    }
    final missing = phone.missingFor(authenticatedPeerId: 'office', roomId: 'common', remoteIds: {message(sequence: 4).id});
    expect(missing.map((envelope) => envelope.sequence), [1, 2, 3]);
  });

  test('unknown history epoch is rejected', () async {
    final phone = journal('phone');
    await expectLater(phone.receive(authenticatedPeerId: 'home', envelope: message(epoch: 2)), throwsA(isA<SyncRejected>()));
  });

  test('replayed membership cannot roll back revocation', () {
    final phone = journal('phone')..applyVerifiedGrant(grant(generation: 2, members: {'home', 'phone'}));
    expect(() => phone.applyVerifiedGrant(grant()), throwsA(isA<SyncRejected>()));
    expect(() => phone.missingFor(authenticatedPeerId: 'office', roomId: 'common', remoteIds: {}), throwsA(isA<SyncRejected>()));
  });

  test('revocation during asynchronous verification invalidates in-flight insert', () async {
    final check = Completer<bool>();
    final phone = MessageJournal(localDeviceId: 'phone', verify: (_) => check.future)..applyVerifiedGrant(grant());
    final receive = phone.receive(
      authenticatedPeerId: 'office',
      envelope: message(author: 'office'),
    );
    phone.applyVerifiedGrant(grant(generation: 2, members: {'home', 'phone'}));
    check.complete(true);
    await expectLater(receive, throwsA(isA<SyncRejected>()));
    expect(phone.messages, isEmpty);
  });

  test('future-only grant never forwards old retained history', () async {
    final phone = journal('phone');
    await phone.receive(authenticatedPeerId: 'home', envelope: message());
    phone.applyVerifiedGrant(
      grant(
        generation: 2,
        epochs: {1, 2},
        overrides: {
          'office': {2},
        },
      ),
    );
    await phone.receive(authenticatedPeerId: 'home', envelope: message(epoch: 2, sequence: 2));
    final missing = phone.missingFor(authenticatedPeerId: 'office', roomId: 'common', remoteIds: {});
    expect(missing.single.epoch, 2);
  });

  test('input collections cannot be mutated to change verified data', () {
    final bytes = [1];
    final envelope = Envelope(roomId: 'common', authorId: 'home', sequence: 1, epoch: 1, encryptedBody: bytes, signature: [7]);
    bytes[0] = 2;
    expect(envelope.encryptedBody, [1]);
    expect(() => envelope.encryptedBody[0] = 3, throwsUnsupportedError);
    final members = {'home', 'phone'};
    final policy = grant(members: members);
    members.add('office');
    expect(policy.contains('office'), isFalse);
  });

  test('batch size is bounded and respects known message identities', () async {
    final phone = journal('phone');
    for (var i = 1; i <= 3; i++) {
      await phone.receive(
        authenticatedPeerId: 'home',
        envelope: message(sequence: i),
      );
    }
    final result = phone.missingFor(authenticatedPeerId: 'office', roomId: 'common', remoteIds: {message().id}, limit: 1);
    expect(result.single.sequence, 2);
    expect(() => phone.missingFor(authenticatedPeerId: 'office', roomId: 'common', remoteIds: {}, limit: 1001), throwsArgumentError);
  });
}
