// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../connection/ensemble_id.dart';
import '../crdt_types.dart';
import 'document_id.dart';
import 'engram_limits.dart';
import 'record_format.dart';
import 'record_keys.dart';

/// An edit record, ready to send or store, and the hash its dependents name.
typedef SealedRecord = ({Uint8List bytes, RecordHash hash});

/// Makes [change], an edit to [document] in [engram], into an edit record:
/// sealed with [key] and signed by [signer], whose peer ID must be the
/// change's.
///
/// [dependencies] gives the hash of the record that carries each edit the
/// change depends on, and must name exactly those. Throws an [ArgumentError]
/// if it doesn't, if there are more than [maxDependencies], or if the change
/// is too large for a record under [limits]: such a change can't be sent.
Future<SealedRecord> sealEditRecord({
  required EnsembleId engram,
  required DocumentId document,
  required Change change,
  required Map<OperationId, RecordHash> dependencies,
  required EngramKey key,
  required SigningKeyPair signer,
  required EngramLimits limits,
}) => sealEditRecordWithNonce(
  engram: engram,
  document: document,
  change: change,
  dependencies: dependencies,
  key: key,
  signer: signer,
  limits: limits,
);

/// [sealEditRecord], with the body's nonce from [nonce] rather than chosen
/// at random. For test vectors only, and not exported: a nonce used twice
/// under the engram key breaks the encryption of both records.
Future<SealedRecord> sealEditRecordWithNonce({
  required EnsembleId engram,
  required DocumentId document,
  required Change change,
  required Map<OperationId, RecordHash> dependencies,
  required EngramKey key,
  required SigningKeyPair signer,
  required EngramLimits limits,
  List<int> Function()? nonce,
}) async {
  if (dependencies.length != change.deps.length ||
      !change.deps.every(dependencies.containsKey)) {
    throw ArgumentError.value(
      dependencies.keys,
      'dependencies',
      'must name exactly the edits the change depends on',
    );
  }
  final body = change.toBytes();
  if (body[0] != changeSchema) {
    throw StateError(
      'crdt_lf now writes schema ${body[0]}, not $changeSchema.',
    );
  }
  if (body.length + tagLength > limits.bodyCap) {
    throw ArgumentError.value(
      body.length,
      'change',
      'is too large for a record: at most ${limits.bodyCap - tagLength} bytes',
    );
  }
  return sealRecordBody(
    engram: engram,
    document: document,
    edit: change.id,
    dependencies: [
      for (final MapEntry(:key, :value) in dependencies.entries)
        (edit: key, hash: value),
    ],
    body: body,
    key: key,
    signer: signer,
    nonce: nonce,
  );
}

/// Seals [body] into a record as it stands, without checking that it is a
/// change, or that it matches [edit] and [dependencies]: [sealEditRecord]
/// does. Tests use it to make records an honest writer never would.
Future<SealedRecord> sealRecordBody({
  required EnsembleId engram,
  required DocumentId document,
  required OperationId edit,
  required List<Dependency> dependencies,
  required Uint8List body,
  required EngramKey key,
  required SigningKeyPair signer,
  List<int> Function()? nonce,
}) async {
  final start = RecordHeader.encodeStart(
    engram: engram,
    document: document,
    edit: edit,
    dependencies: dependencies,
    keyId: key.id,
    nonce: nonce?.call() ?? _randomNonce(),
  );
  final box = await Xchacha20.poly1305Aead().encrypt(
    body,
    secretKey: SecretKey(key.secret),
    nonce: Uint8List.sublistView(start, start.length - nonceLength),
    aad: start,
  );
  final sealed =
      (BytesBuilder(copy: false)
            ..add(box.cipherText)
            ..add(box.mac.bytes))
          .toBytes();
  final bodyHash = RecordHash((await Sha256().hash(sealed)).bytes);
  final signed = RecordHeader.encodeSigned(start, sealed.length, bodyHash);
  final signature = await signer.sign([...signingContext, ...signed]);
  final bytes =
      (BytesBuilder(copy: false)
            ..add(signed)
            ..add(signature)
            ..add(sealed))
          .toBytes();
  return (bytes: bytes, hash: RecordHash((await Sha256().hash(signed)).bytes));
}

final _random = Random.secure();

List<int> _randomNonce() => [
  for (var i = 0; i < nonceLength; i++) _random.nextInt(256),
];
