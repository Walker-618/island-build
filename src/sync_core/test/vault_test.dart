import 'dart:convert';
import 'dart:io';

import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:test/test.dart';

void main() {
  test('short passwords work and changing one keeps records and encrypted drafts', () async {
    final directory = await Directory.systemTemp.createTemp('island-password-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/history.vault');
    final vault = await LocalVault.create(file, '8', {
      'records': ['existing'],
    });
    addTearDown(vault.close);
    await vault.saveDrafts({
      'room': {'text': 'draft'},
    });
    final unchanged = await file.readAsString();
    await expectLater(vault.changePassword('wrong', '新'), throwsA(isA<Exception>()));
    expect(await file.readAsString(), unchanged);
    await vault.changePassword('8', '新');
    await vault.close();
    await expectLater(LocalVault.open(file, '8'), throwsA(isA<Exception>()));
    final reopened = await LocalVault.open(file, '新');
    addTearDown(reopened.close);
    expect(reopened.snapshot['records'], ['existing']);
    expect((reopened.snapshot['drafts'] as Map)['room'], {'text': 'draft'});
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('drafts persist separately and a committed send invalidates the old draft', () async {
    final directory = await Directory.systemTemp.createTemp('lanchat-drafts-test-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/history.vault');
    final sidecar = File('${file.path}.drafts');
    const password = 'a-test-password-2026';
    final vault = await LocalVault.create(file, password, {'messages': []});
    final mainBefore = await file.readAsString();
    final draft = {
      'a': {'text': 'private unsent note'},
    };
    await vault.saveDrafts(draft);
    expect(await file.readAsString(), mainBefore);
    expect(await sidecar.readAsString(), isNot(contains('private unsent note')));
    await vault.close();
    final reopened = await LocalVault.open(file, password);
    expect(reopened.snapshot['drafts'], draft);
    await reopened.save({
      'messages': ['sent'],
      'drafts': {},
    });
    await reopened.close();
    expect(await sidecar.exists(), isTrue);
    final afterSend = await LocalVault.open(file, password);
    expect(afterSend.snapshot['messages'], ['sent']);
    expect(afterSend.snapshot['drafts'], isEmpty);
    await afterSend.close();
  });

  test('encrypted snapshot survives reopen; wrong password and tamper fail without overwriting', () async {
    final directory = await Directory.systemTemp.createTemp('lanchat-vault-test-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/history.vault');
    const password = 'a-test-password-2026';
    final vault = await LocalVault.create(file, password, {'text': 'private login example', 'sequence': 1});
    final first = await file.readAsString();
    expect(first, isNot(contains('private login example')));
    if (Platform.isWindows) {
      await expectLater(LocalVault.open(file, password), throwsA(isA<FileSystemException>()));
    }
    await vault.save({'text': 'second snapshot', 'sequence': 2});
    final second = await file.readAsString();
    // A failed temporary write must preserve both the file and live state.
    final blockedTemporary = await Directory('${file.path}.next').create();
    await expectLater(vault.save({'sequence': 999}), throwsA(isA<FileSystemException>()));
    expect(await file.readAsString(), second);
    expect(vault.snapshot['sequence'], 2);
    await blockedTemporary.delete();
    await Future.wait([
      vault.save({'sequence': 3}),
      vault.save({'sequence': 4}),
    ]);
    final valid = await file.readAsString();
    expect(valid, isNot(first));
    await vault.close();
    final reopened = await LocalVault.open(file, password);
    expect(reopened.snapshot['sequence'], 4);
    await reopened.close();
    await expectLater(LocalVault.open(file, 'incorrect-password'), throwsA(isA<Exception>()));
    expect(await file.readAsString(), valid);
    final tampered = jsonDecode(valid) as Map<String, dynamic>;
    final payload = tampered['payload'] as Map<String, dynamic>;
    final bytes = base64Decode(payload['body'] as String);
    bytes[0] ^= 1;
    payload['body'] = base64Encode(bytes);
    await file.writeAsString(jsonEncode(tampered), flush: true);
    await expectLater(LocalVault.open(file, password), throwsA(isA<Exception>()));
    expect(() => reopened.save({'sequence': 3}), throwsStateError);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
