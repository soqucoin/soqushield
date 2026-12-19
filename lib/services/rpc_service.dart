import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models/wallet_keys.dart';

/// JSON-RPC client for the Soqucoin node via the selected network's proxy
/// (`_endpoints`): HTTPS to the proxy, which forwards to soqucoind.
///
/// All methods are safe (read-only or tx broadcast) —
/// dangerous methods are blocked at the Worker layer.
class RpcService {
  /// Production RPC endpoints.
  ///
  /// Both hostnames are permanent; each route fronts that network's node.
  static const Map<SoqNetwork, String> _endpoints = {
    SoqNetwork.stagenet: 'https://staging-rpc.soqu.org',  // the stagenet node
    SoqNetwork.mainnet:  'https://mainnet-rpc.soqu.org',  // the mainnet node, live since 2026-10-13
  };

  final http.Client _client;
  SoqNetwork _network;
  int _requestId = 0;

  RpcService({
    http.Client? client,
    SoqNetwork network = SoqNetwork.stagenet,
  })  : _client = client ?? http.Client(),
        _network = network;

  /// Switch network
  void setNetwork(SoqNetwork network) => _network = network;

  /// The currently selected network.
  SoqNetwork get network => _network;

  /// Get the current endpoint URL
  String get endpoint => _endpoints[_network]!;

  /// Endpoint hostname for [network] — display surfaces read THIS so settings
  /// tiles can never drift from what the client actually calls (bead m4f P1).
  static String hostFor(SoqNetwork network) =>
      Uri.parse(_endpoints[network]!).host;

  // ── Blockchain Info ──

  /// Get current block count.
  Future<int> getBlockCount() async {
    final result = await _call('getblockcount');
    return result as int;
  }

  /// Get blockchain info (chain, blocks, headers, difficulty, etc.)
  Future<Map<String, dynamic>> getBlockchainInfo() async {
    final result = await _call('getblockchaininfo');
    return result as Map<String, dynamic>;
  }

  /// Get network info (version, subversion, connections, etc.)
  Future<Map<String, dynamic>> getNetworkInfo() async {
    final result = await _call('getnetworkinfo');
    return result as Map<String, dynamic>;
  }

  /// Get best block hash.
  Future<String> getBestBlockHash() async {
    final result = await _call('getbestblockhash');
    return result as String;
  }

  /// Get current difficulty.
  Future<double> getDifficulty() async {
    final result = await _call('getdifficulty');
    return (result as num).toDouble();
  }

  /// Get mining info (hashrate, blocks, difficulty).
  Future<Map<String, dynamic>> getMiningInfo() async {
    final result = await _call('getmininginfo');
    return result as Map<String, dynamic>;
  }

  /// Get mempool info.
  Future<Map<String, dynamic>> getMempoolInfo() async {
    final result = await _call('getmempoolinfo');
    return result as Map<String, dynamic>;
  }

  // ── Blocks ──

  /// Get block hash by height.
  Future<String> getBlockHash(int height) async {
    final result = await _call('getblockhash', [height]);
    return result as String;
  }

  /// Get block by hash (verbose).
  Future<Map<String, dynamic>> getBlock(String hash, {int verbosity = 1}) async {
    final result = await _call('getblock', [hash, verbosity]);
    return result as Map<String, dynamic>;
  }

  // ── Transactions ──

  /// Get raw transaction by txid.
  Future<Map<String, dynamic>> getRawTransaction(String txid, {bool verbose = true}) async {
    final result = await _call('getrawtransaction', [txid, verbose ? 1 : 0]);
    return result as Map<String, dynamic>;
  }

  /// The most calls the public routes take in one JSON-RPC batch; their
  /// Workers count a batch as one request.
  static const int maxBatch = 10;

  /// The serialized bytes, in hex, of each transaction in [txids], by txid:
  /// one JSON-RPC batch of `getrawtransaction` verbose 0 calls, each with its
  /// txid as its id. Without a transaction index the node still finds a
  /// confirmed transaction while one of its outputs is unspent, and any
  /// transaction in its mempool. The answers are matched to the calls by id;
  /// an answer missing, repeated or not asked for is a [FormatException]. A
  /// call the node refuses throws its [RpcException], and a batch the route
  /// refuses whole (a 429 past its limit) throws the route's.
  Future<Map<String, String>> getRawTransactionHexes(List<String> txids) async {
    if (txids.isEmpty ||
        txids.length > maxBatch ||
        txids.toSet().length != txids.length) {
      throw ArgumentError.value(txids, 'txids', '1 to $maxBatch distinct txids');
    }
    final data = await _post([
      for (final txid in txids)
        {
          'jsonrpc': '1.0',
          'id': txid,
          'method': 'getrawtransaction',
          'params': [txid, 0],
        },
    ]);
    if (data is! List || data.length != txids.length) {
      throw const FormatException('getrawtransaction batch: not one answer a call');
    }
    final answers = <String, Map<dynamic, dynamic>>{};
    for (final answer in data) {
      final id = answer is Map ? answer['id'] : null;
      if (id is! String || !txids.contains(id) || answers.containsKey(id)) {
        throw const FormatException('getrawtransaction batch: an answer to no call');
      }
      answers[id] = answer as Map;
    }
    final hexes = <String, String>{};
    for (final txid in txids) {
      final answer = answers[txid]!;
      final error = answer['error'];
      if (error != null) {
        if (error is! Map) {
          throw const FormatException('getrawtransaction batch: an error with no code');
        }
        final code = error['code'];
        final message = error['message'];
        throw RpcException(
          code: code is int ? code : -1,
          message: message is String ? message : 'Unknown RPC error',
        );
      }
      final result = answer['result'];
      if (result is! String) {
        throw const FormatException('getrawtransaction returned no hex');
      }
      hexes[txid] = result;
    }
    return hexes;
  }

  /// Broadcast a signed raw transaction hex.
  /// Returns the gateway's reply, which claims to be the transaction ID. A
  /// caller that holds the bytes computes the ID from them instead.
  Future<String> sendRawTransaction(String txHex) async {
    final result = await _call('sendrawtransaction', [txHex]);
    return result as String;
  }

  /// Decode a raw transaction hex without broadcasting.
  Future<Map<String, dynamic>> decodeRawTransaction(String txHex) async {
    final result = await _call('decoderawtransaction', [txHex]);
    return result as Map<String, dynamic>;
  }

  /// Get a specific UTXO.
  Future<Map<String, dynamic>?> getTxOut(String txid, int vout, {bool includeMempool = true}) async {
    final result = await _call('gettxout', [txid, vout, includeMempool]);
    if (result == null) return null;
    return result as Map<String, dynamic>;
  }

  // ── Fee Estimation ──

  /// The rate answered when the node has no estimate, in SOQ/kB of virtual
  /// size: 0.01, the node's -blockmintxfee, which is the least rate the
  /// transaction builder prices (TxBuilder.minFeeRateSatPerKb).
  static const double noEstimateFeeRate = 0.01;

  /// Estimate smart fee for confirmation within N blocks.
  /// Returns feerate in SOQ/kB, or [noEstimateFeeRate] if no estimate is
  /// available.
  Future<double> estimateSmartFee(int confTarget) async {
    final result = await _call('estimatesmartfee', [confTarget]) as Map<String, dynamic>;
    final feerate = result['feerate'];
    // A node with no estimate answers feerate -1 (a 2.7.0 node answers its
    // -blockmintxfee instead). The rate returned is the one the builder
    // prices such a send at, so the fee shown is the fee deducted.
    if (feerate == null || feerate == -1) return noEstimateFeeRate;
    return (feerate as num).toDouble();
  }

  // ── Address ──

  /// Validate an address.
  Future<Map<String, dynamic>> validateAddress(String address) async {
    final result = await _call('validateaddress', [address]);
    return result as Map<String, dynamic>;
  }

  // ── Health ──

  /// Check if the RPC proxy is reachable.
  Future<bool> isHealthy() async {
    try {
      final response = await _client.get(
        Uri.parse('$endpoint/health'),
      ).timeout(const Duration(seconds: 5));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        return data['status'] == 'ok';
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  // ── Core JSON-RPC ──

  /// Low-level JSON-RPC 1.0 call.
  Future<dynamic> _call(String method, [List<dynamic>? params]) async {
    _requestId++;
    final data = await _post({
      'jsonrpc': '1.0',
      'id': 'soqshield-$_requestId',
      'method': method,
      'params': params ?? [],
    });
    return data is Map ? data['result'] : null;
  }

  /// POSTs [payload], a call or a batch, and returns the answer decoded, or
  /// null if it is not JSON. An answer that is one JSON-RPC error (a call the
  /// node refused, or a request the route refused whole) throws its
  /// [RpcException], and so does a status other than 200 without a JSON
  /// object.
  Future<dynamic> _post(Object payload) async {
    try {
      final response = await _client.post(
        Uri.parse(endpoint),
        headers: {'Content-Type': 'application/json'},
        body: json.encode(payload),
      ).timeout(const Duration(seconds: 30));

      // Try to parse JSON body regardless of status code.
      // The node returns error details in the body even on 500.
      dynamic data;
      try {
        data = json.decode(response.body);
      } catch (_) {
        // Body isn't valid JSON (e.g., nginx error page)
      }

      // If we got a parsed JSON error, use the node's message
      if (data is Map && data['error'] != null) {
        final errMsg = data['error']['message'] as String? ?? 'Unknown RPC error';
        final errCode = data['error']['code'] as int? ?? -1;
        throw RpcException(code: errCode, message: errMsg);
      }

      // Non-200 with no parseable error body
      if (response.statusCode != 200 && data is! Map) {
        throw RpcException(
          code: response.statusCode,
          message: 'HTTP ${response.statusCode}: ${response.reasonPhrase}',
        );
      }

      return data;
    } on RpcException {
      rethrow;
    } catch (e) {
      throw RpcException(
        code: -1,
        message: 'Network error: $e',
      );
    }
  }

  /// Dispose the HTTP client.
  void dispose() => _client.close();
}

/// RPC error with code and message.
class RpcException implements Exception {
  final int code;
  final String message;

  const RpcException({required this.code, required this.message});

  @override
  String toString() => 'RpcException($code): $message';
}
