// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Lists the BrainFrame peers this phone finds on the local network. Start the
// desktop demo (`dart run example/discover.dart` in brainframe-sync) on another
// device on the same network to have something to find.

import 'dart:async';
import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:brainframe_sync_flutter/brainframe_sync_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

void main() => runApp(const MaterialApp(home: DiscoveryPage()));

/// Starts and stops discovery, and lists what it reports.
class DiscoveryPage extends StatefulWidget {
  /// Creates the page.
  const DiscoveryPage({super.key});

  @override
  State<DiscoveryPage> createState() => _DiscoveryPageState();
}

class _DiscoveryPageState extends State<DiscoveryPage> {
  final _discovery = createPeerDiscovery();
  final _log = <String>[];
  ServerSocket? _server;
  bool _isBusy = false;

  @override
  void initState() {
    super.initState();
    _discovery.events.listen(
      (event) => _add(
        '${event is CandidateFound ? 'found' : 'lost '} ${event.candidate}',
      ),
      onError: (Object error) => _add('error $error'),
    );
  }

  void _add(String line) => setState(() => _log.insert(0, line));

  Future<void> _toggle() async {
    setState(() => _isBusy = true);
    try {
      final server = _server;
      if (server == null) {
        // A real port to announce. Nothing listens behind it yet.
        final opened = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
        opened.listen((socket) => socket.destroy());
        try {
          await _discovery.start(port: opened.port);
        } on Object {
          await opened.close();
          rethrow;
        }
        _server = opened;
        _add('started, announcing port ${opened.port}');
        await _describeInterfaces();
      } else {
        await _discovery.stop();
        await server.close();
        _server = null;
        _add('stopped');
      }
    } on Object catch (error) {
      _add('error $error');
    } finally {
      setState(() => _isBusy = false);
    }
  }

  /// Lists the network interfaces, and on Android which ones discovery uses.
  /// If nothing is ever found, this is the first thing to check.
  Future<void> _describeInterfaces() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    final isAndroid = defaultTargetPlatform == TargetPlatform.android;
    for (final interface in interfaces) {
      final isUsed = !isAndroid || isLocalNetworkInterface(interface);
      _add(
        'interface ${interface.name} '
        '${interface.addresses.map((a) => a.address).join(', ')}'
        '${isUsed ? '' : ' (not used)'}',
      );
    }
    if (interfaces.isEmpty) _add('no network interfaces found');
  }

  @override
  void dispose() {
    unawaited(_discovery.stop());
    unawaited(_server?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('BrainFrame discovery')),
    floatingActionButton: FloatingActionButton.extended(
      onPressed: _isBusy ? null : _toggle,
      label: Text(_server == null ? 'Start' : 'Stop'),
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [for (final line in _log) Text(line)],
    ),
  );
}
