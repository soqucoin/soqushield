// A regtest node of the tests' own: the soqucoind binary a developer names
// in SOQUCOIND, started with a new data directory under the system's
// temporary directory, its JSON-RPC bound to the loopback address on a free
// port with credentials made for the run, and stopped and removed by the
// test that started it. No wallet: blocks are mined to an address.
import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:math' show Random;

import 'rpc_node.dart';

/// The environment variable that names the node binary. Unset, the tests
/// that need a node are skipped.
const String soqucoindVariable = 'SOQUCOIND';

/// The binary named in [soqucoindVariable], or null.
String? soqucoindPath() {
  final path = Platform.environment[soqucoindVariable];
  return path == null || path.isEmpty ? null : path;
}

final class RegtestNode {
  RegtestNode._(this._process, this._dir, this.rpc);

  final Process _process;
  final Directory _dir;

  /// The node's JSON-RPC client.
  final RpcNode rpc;

  bool _stopped = false;

  /// Starts [binary] on regtest and returns once it answers
  /// getblockcount, within [ready]. A node that exits first or does not
  /// answer in time is stopped, its directory removed, and the failure
  /// thrown with the end of its log.
  static Future<RegtestNode> start(
    String binary, {
    Duration ready = const Duration(seconds: 60),
  }) async {
    final dir = await Directory.systemTemp.createTemp('soq_swap_regtest_');
    final loopback = InternetAddress.loopbackIPv4.address;
    final port = await _freePort();
    final random = Random.secure();
    String token() => [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    final user = 'swap${token().substring(0, 8)}';
    final password = token();
    final Process process;
    try {
      process = await Process.start(binary, [
        '-regtest',
        '-server',
        '-listen=0',
        '-dnsseed=0',
        '-upnp=0',
        '-discover=0',
        '-disablewallet=1',
        '-enablemining=1',
        '-txindex=1',
        '-printtoconsole=0',
        '-maxreorgdepth=288',
        '-rpcuser=$user',
        '-rpcpassword=$password',
        '-rpcbind=$loopback',
        '-rpcallowip=$loopback',
        '-rpcport=$port',
        '-datadir=${dir.path}',
        '-daemon=0',
      ], workingDirectory: dir.path);
    } on Object {
      await dir.delete(recursive: true);
      rethrow;
    }
    final printed = StringBuffer();
    process.stdout.drain<void>();
    process.stderr.transform(utf8.decoder).listen(printed.write);
    final node = RegtestNode._(process, dir, RpcNode(port, user, password));
    var exited = false;
    unawaited(process.exitCode.then((_) => exited = true));
    final until = DateTime.now().add(ready);
    while (true) {
      try {
        await node.rpc.request('getblockcount');
        return node;
      } on Object catch (e) {
        if (exited || DateTime.now().isAfter(until)) {
          final log = await node._logTail();
          await node.stop();
          throw StateError(
            'the regtest node did not answer on port $port: $e\n'
            '${printed.isEmpty ? '' : 'stderr: $printed\n'}$log',
          );
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  static Future<int> _freePort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  Future<String> _logTail() async {
    final log = File('${_dir.path}/regtest/debug.log');
    if (!await log.exists()) return '';
    final lines = await log.readAsLines();
    return 'debug.log:\n${lines.skip(lines.length > 30 ? lines.length - 30 : 0).join('\n')}';
  }

  /// generatetoaddress: [n] blocks mined to [address], their hashes.
  Future<List<String>> mine(int n, String address) async {
    final hashes = await rpc.request('generatetoaddress', [n, address]);
    return [for (final h in hashes as List<Object?>) h as String];
  }

  /// getblockcount.
  Future<int> height() async =>
      (await rpc.request('getblockcount') as JsonNumber).asInt!;

  /// Stops the node through the stop call, waits for it to exit, killing it
  /// after [grace], and removes its directory. A second call does nothing.
  Future<void> stop({Duration grace = const Duration(seconds: 30)}) async {
    if (_stopped) return;
    _stopped = true;
    try {
      await rpc.request('stop');
    } on Object {
      // The node may be down already; the wait below decides.
    }
    rpc.close();
    try {
      await _process.exitCode.timeout(grace);
    } on TimeoutException {
      _process.kill(ProcessSignal.sigkill);
      await _process.exitCode;
    }
    await _dir.delete(recursive: true);
  }
}
