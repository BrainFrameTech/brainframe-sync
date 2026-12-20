// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:cryptography/cryptography.dart';
import 'package:brainframe_sync/src/connection/noise.dart';
import 'package:test/test.dart';

Uint8List _bytes(Object? hex) {
  final text = hex! as String;
  return Uint8List.fromList([
    for (var i = 0; i < text.length; i += 2)
      int.parse(text.substring(i, i + 2), radix: 16),
  ]);
}

final _unreadable = throwsA(isA<NoiseException>());

void main() {
  group('published test vectors', () {
    final vectors =
        jsonDecode(
              File('test/connection/noise_vectors.json').readAsStringSync(),
            )
            as List<Object?>;

    for (final entry in vectors.cast<Map<String, Object?>>()) {
      test('${entry['source']}', () async {
        Future<ConnectionKeyPair> pair(String name) =>
            ConnectionKeyPair.fromPrivateKey(_bytes(entry[name]));
        final messages = (entry['messages']! as List<Object?>)
            .cast<Map<String, Object?>>();

        final caller = await IkInitiator.start(
          local: await pair('init_static'),
          remote: ConnectionKey(_bytes(entry['init_remote_static'])),
          prologue: _bytes(entry['init_prologue']),
          payload: _bytes(messages[0]['payload']),
          ephemeral: await pair('init_ephemeral'),
        );
        expect(caller.message, _bytes(messages[0]['ciphertext']));

        final called = await IkResponder.read(
          local: await pair('resp_static'),
          prologue: _bytes(entry['resp_prologue']),
          message: caller.message,
        );
        expect(called.caller, (await pair('init_static')).publicKey);
        expect(called.payload, _bytes(messages[0]['payload']));

        final answer = await called.answer(
          payload: _bytes(messages[1]['payload']),
          ephemeral: await pair('resp_ephemeral'),
        );
        expect(answer.message, _bytes(messages[1]['ciphertext']));
        final finished = await caller.finish(answer.message);
        expect(finished.payload, _bytes(messages[1]['payload']));

        expect(answer.session.handshakeHash, finished.session.handshakeHash);
        if (entry['handshake_hash'] case final hash?) {
          expect(finished.session.handshakeHash, _bytes(hash));
        }

        // The caller and the called peer take turns.
        for (final (i, message) in messages.skip(2).indexed) {
          final (from, to) = i.isEven
              ? (finished.session, answer.session)
              : (answer.session, finished.session);
          final encrypted = await from.encrypt(_bytes(message['payload']));
          expect(encrypted, _bytes(message['ciphertext']));
          expect(await to.decrypt(encrypted), _bytes(message['payload']));
        }
      });
    }

    test('there are two, from different implementations', () {
      expect(vectors, hasLength(2));
    });
  });

  group('handshake', () {
    late ConnectionKeyPair alice;
    late ConnectionKeyPair bob;
    const prologue = [1, 2, 3];

    setUp(() async {
      alice = await ConnectionKeyPair.generate();
      bob = await ConnectionKeyPair.generate();
    });

    Future<IkInitiator> call() => IkInitiator.start(
      local: alice,
      remote: bob.publicKey,
      prologue: prologue,
    );

    Future<IkResponder> read(
      Uint8List message, {
      ConnectionKeyPair? local,
      List<int> agreed = prologue,
    }) => IkResponder.read(
      local: local ?? bob,
      prologue: agreed,
      message: message,
    );

    test('messages have the sizes in the design', () async {
      final caller = await call();
      expect(caller.message, hasLength(96));
      final answer = await (await read(caller.message)).answer();
      expect(answer.message, hasLength(48));
    });

    test('two calls never look alike', () async {
      expect((await call()).message, isNot((await call()).message));
    });

    test('the first message does not show who is calling or called', () async {
      final text = ConnectionKeyText.of((await call()).message);
      expect(text, isNot(contains('${alice.publicKey}')));
      expect(text, isNot(contains('${bob.publicKey}')));
    });

    test('only the peer being called can read the first message', () async {
      final stranger = await ConnectionKeyPair.generate();
      final message = (await call()).message;
      await expectLater(read(message, local: stranger), _unreadable);
      await expectLater(read(message, local: alice), _unreadable);
    });

    test('both ends must give the same prologue', () async {
      final message = (await call()).message;
      await expectLater(read(message, agreed: [1, 2, 4]), _unreadable);
      await expectLater(read(message, agreed: []), _unreadable);
    });

    test('a change to any byte of either message is noticed', () async {
      final caller = await call();
      for (var i = 0; i < caller.message.length; i++) {
        final altered = Uint8List.fromList(caller.message)..[i] ^= 1;
        await expectLater(read(altered), _unreadable, reason: 'byte $i');
      }
      for (var i = 0; i < 48; i++) {
        final again = await call();
        final answer = await (await read(again.message)).answer();
        answer.message[i] ^= 1;
        await expectLater(
          again.finish(answer.message),
          _unreadable,
          reason: 'answer byte $i',
        );
      }
    });

    test('messages of the wrong length are refused', () async {
      final message = (await call()).message;
      for (final length in [0, 1, 32, 80, 95]) {
        await expectLater(
          read(Uint8List.sublistView(message, 0, length)),
          _unreadable,
        );
        final caller = await call();
        await expectLater(
          caller.finish(Uint8List(length.clamp(0, 47))),
          _unreadable,
        );
      }
      await expectLater(read(Uint8List(noiseMaxMessage + 1)), _unreadable);
    });

    test('keys that give everyone the same secret are refused', () async {
      for (final first in [0, 1]) {
        final weak = Uint8List(96)..[0] = first;
        await expectLater(read(weak), _unreadable);
        final caller = await call();
        await expectLater(
          caller.finish(Uint8List(48)..[0] = first),
          _unreadable,
        );
        await expectLater(
          IkInitiator.start(
            local: alice,
            remote: ConnectionKey(Uint8List(32)..[0] = first),
            prologue: prologue,
          ),
          _unreadable,
        );
      }
    });

    test('a peer never calls itself', () async {
      await expectLater(
        IkInitiator.start(
          local: alice,
          remote: alice.publicKey,
          prologue: prologue,
        ),
        _unreadable,
      );
    });

    test('a call that comes from our own key is refused', () async {
      // Our own code won't build this call, but another implementation could.
      // The independent builder is right if bob accepts its call from alice.
      final fromAlice = await _firstMessage(alice, bob.publicKey, prologue);
      expect((await read(fromAlice)).caller, alice.publicKey);
      final fromBob = await _firstMessage(bob, bob.publicKey, prologue);
      await expectLater(read(fromBob), _unreadable);
    });

    test('an answer from another peer is refused', () async {
      final caller = await call();
      final other = await call();
      final answer = await (await read(other.message)).answer();
      await expectLater(caller.finish(answer.message), _unreadable);
    });

    test(
      'a recorded call is answered, but its sender learns nothing',
      () async {
        final recorded = (await call()).message;
        final first = await (await read(recorded)).answer();
        final replayed = await (await read(recorded)).answer();
        expect(replayed.message, isNot(first.message));
        expect(
          replayed.session.handshakeHash,
          isNot(first.session.handshakeHash),
        );
      },
    );

    test('each step works once', () async {
      final caller = await call();
      final called = await read(caller.message);
      final answer = await called.answer();
      await caller.finish(answer.message);
      await expectLater(called.answer(), throwsStateError);
      await expectLater(caller.finish(answer.message), throwsStateError);
    });
  });

  group('session', () {
    late NoiseSession alice;
    late NoiseSession bob;

    setUp(() async {
      final local = await ConnectionKeyPair.generate();
      final remote = await ConnectionKeyPair.generate();
      final caller = await IkInitiator.start(
        local: local,
        remote: remote.publicKey,
        prologue: const [],
      );
      final called = await IkResponder.read(
        local: remote,
        prologue: const [],
        message: caller.message,
      );
      final answer = await called.answer();
      bob = answer.session;
      alice = (await caller.finish(answer.message)).session;
    });

    test('carries messages both ways, from empty to the largest', () async {
      for (final size in [0, 1, 1000, noiseMaxPlaintext]) {
        final content = Uint8List(size)..fillRange(0, size, 7);
        final sent = await alice.encrypt(content);
        expect(sent, hasLength(size + noiseTagLength));
        expect(await bob.decrypt(sent), content);
        expect(await alice.decrypt(await bob.encrypt(content)), content);
      }
    });

    test('refuses to encrypt more than one message can hold', () {
      expect(
        () => alice.encrypt(Uint8List(noiseMaxPlaintext + 1)),
        throwsArgumentError,
      );
    });

    test('messages encrypted at the same time never share a number', () async {
      final sent = await Future.wait([
        for (var i = 0; i < 20; i++) alice.encrypt(const [5]),
      ]);
      expect(sent.map((message) => '$message').toSet(), hasLength(20));
      final read = await Future.wait(sent.map(bob.decrypt));
      expect(read, everyElement([5]));
    });

    test('a repeated message ends the session', () async {
      final sent = await alice.encrypt(const [1]);
      await bob.decrypt(sent);
      await expectLater(bob.decrypt(sent), _unreadable);
    });

    test('a skipped message ends the session', () async {
      await alice.encrypt(const [1]);
      await expectLater(
        bob.decrypt(await alice.encrypt(const [2])),
        _unreadable,
      );
    });

    test('a message sent back to its sender ends the session', () async {
      await expectLater(
        alice.decrypt(await alice.encrypt(const [1])),
        _unreadable,
      );
    });

    test('messages of impossible lengths end the session', () async {
      await expectLater(bob.decrypt(Uint8List(15)), _unreadable);
      await expectLater(
        alice.decrypt(Uint8List(noiseMaxMessage + 1)),
        _unreadable,
      );
    });

    test('nothing works after a failure, even valid messages', () async {
      final altered = await alice.encrypt(const [1])
        ..[0] ^= 1;
      final valid = await alice.encrypt(const [2]);
      await Future.wait([
        expectLater(bob.decrypt(altered), _unreadable),
        expectLater(bob.decrypt(valid), _unreadable),
      ]);
      await expectLater(bob.decrypt(valid), _unreadable);
      expect(() => bob.encrypt(const [3]), _unreadable);
    });
  });

  test('the exception gives no reason', () {
    expect('${const NoiseException()}', contains('could not be read'));
  });
}

/// Builds the first handshake message straight from the primitives, without
/// the checks in [IkInitiator], as another implementation might.
Future<Uint8List> _firstMessage(
  ConnectionKeyPair from,
  ConnectionKey to,
  List<int> prologue,
) async {
  var hash = Uint8List.fromList(
    utf8.encode('Noise_IK_25519_ChaChaPoly_SHA256'),
  );
  var chainingKey = hash;
  late List<int> key;
  Future<void> mixHash(List<int> data) async => hash = Uint8List.fromList(
    (await Sha256().hash([...hash, ...data])).bytes,
  );
  Future<List<int>> hmac(List<int> secret, List<int> data) async =>
      (await Hmac.sha256().calculateMac(
        data,
        secretKey: SecretKey(secret),
      )).bytes;
  Future<void> mixKey(ConnectionKeyPair local, ConnectionKey remote) async {
    final temporary = await hmac(
      chainingKey,
      (await local.sharedSecret(remote))!,
    );
    chainingKey = Uint8List.fromList(await hmac(temporary, [1]));
    key = await hmac(temporary, [...chainingKey, 2]);
  }

  Future<List<int>> encryptAndHash(List<int> plaintext) async {
    final box = await Chacha20.poly1305Aead().encrypt(
      plaintext,
      secretKey: SecretKey(key),
      nonce: Uint8List(12),
      aad: hash,
    );
    final ciphertext = [...box.cipherText, ...box.mac.bytes];
    await mixHash(ciphertext);
    return ciphertext;
  }

  final oneTime = await ConnectionKeyPair.generate();
  await mixHash(prologue);
  await mixHash(to.bytes);
  await mixHash(oneTime.publicKey.bytes);
  await mixKey(oneTime, to);
  final identity = await encryptAndHash(from.publicKey.bytes);
  await mixKey(from, to);
  final content = await encryptAndHash(const []);
  return Uint8List.fromList([
    ...oneTime.publicKey.bytes,
    ...identity,
    ...content,
  ]);
}

/// Shows bytes the way [ConnectionKey] prints itself.
abstract final class ConnectionKeyText {
  static String of(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
