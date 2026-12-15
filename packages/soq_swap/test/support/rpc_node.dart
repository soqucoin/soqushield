// The SDK's JSON-RPC client (rpc/client.go at SDK 6f003755e) for the methods
// SoqNode asks and the estimate a FeeSource gives, as a node of the tests:
// the regtest run reaches a node this process started on the loopback
// address through it. It lives under test/
// so that lib/ makes no network call and names no host. It connects to the
// loopback address and nowhere else, so the remote guard of rpc.Client.Call
// (rpc/client.go:258-263) has nothing to refuse.
import 'dart:async';
import 'dart:convert' show base64, jsonEncode, utf8;
import 'dart:io';

import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/find_secret.dart' show equalsIgnoringAsciiCase;

/// The node's error codes the client reads (rpc/client.go:202-210).
const int codeInvalidAddressOrKey = -5;
const int codeClientInInitialDownload = -10;
const int codeTransactionAlreadyInChain = -27;
const int codeInWarmup = -28;

/// rpc.Error (rpc/client.go:215-222): a JSON-RPC error the node returned.
/// The client throws it inside a [SwapException] of the kind rpc.Error.Is
/// gives its code (rpc/client.go:225-236): [SwapErrorKind.transient] in
/// warm-up and initial download, [SwapErrorKind.permanent] for every other
/// code but -27. Go's -27 is ErrAlreadyInChain, neither of the two, and is
/// thrown as it is.
final class RpcError implements Exception {
  const RpcError(this.code, this.message);

  final int code;
  final String message;

  @override
  String toString() => 'RPC error $code: $message';
}

/// transportError (rpc/client.go:241-249): the exchange did not complete,
/// or its reply is not JSON-RPC. The client throws it inside a
/// [SwapErrorKind.transient] refusal; [RpcNode.broadcast] resolves it
/// against the node.
final class RpcTransportError implements Exception {
  const RpcTransportError(this.error);

  final Object error;

  @override
  String toString() => 'transport: $error';
}

/// rpc.ErrUnauthorized (rpc/client.go:198, 298-300): a 401 or 403 before
/// any handler ran. Neither transient nor permanent in Go, so it is no
/// [SwapException].
final class RpcUnauthorized implements Exception {
  const RpcUnauthorized(this.status);

  final int status;

  @override
  String toString() => 'rpc: the node refused the credentials: status $status';
}

/// rpc.ErrTxIDMismatch (rpc/client.go:197, 369-383): the node accepted the
/// transaction under another id than the one the caller computed, or under
/// none. Neither transient nor permanent in Go.
final class RpcTxIdMismatch implements Exception {
  const RpcTxIdMismatch(this.got, this.want);

  /// The id the node returned, '' for a null result.
  final String got;
  final String want;

  @override
  String toString() => got.isEmpty
      ? 'rpc: the node returned no txid for a transaction the caller '
            'computed as $want'
      : 'rpc: the node returned txid $got for a transaction the caller '
            'computed as $want';
}

/// The JSON-RPC client of one node on the loopback address at [port].
///
/// Each reply is read as Go reads it into its struct, a null leaving a
/// field at its zero value and another type refused with a
/// [FormatException], Go's unnamed parse error, with two differences for
/// text no node prints: a key is read by the name the node prints, where
/// Go also takes it in another case, and an amount must be a JSON number,
/// where json.Number also takes one quoted.
final class RpcNode implements SoqNode, FeeSource {
  RpcNode(
    this.port,
    String user,
    String password, {
    this.limits = defaultFeeLimits,
    this.timeout = const Duration(seconds: 30),
  }) : _auth = 'Basic ${base64.encode(utf8.encode('$user:$password'))}',
       _uri = Uri(
         scheme: 'http',
         host: InternetAddress.loopbackIPv4.address,
         port: port,
         path: '/',
       );

  final int port;

  /// The fee limits whose ceiling [feeRateShorsPerVB] clamps to, as Go's
  /// reads tx.MaxFeeRateShorsPerVB.
  final FeeLimits limits;

  /// The bound of one exchange: rpc.Client's per-request timeout
  /// (rpc/client.go:107).
  final Duration timeout;

  final String _auth;
  final Uri _uri;
  final HttpClient _http = HttpClient();

  /// Closes the client's connections.
  void close() => _http.close(force: true);

  /// One call and its result read, numbers as [JsonNumber]: Client.Call
  /// for the steps of a test that no SoqNode method covers.
  Future<Object?> request(String method, [List<Object?> params = const []]) =>
      _call(method, params).then((r) => r.value);

  /// Client.Call (rpc/client.go:257-319): the request in JSON-RPC 1.0 with
  /// Basic Auth, the status read before the body, and the result's text
  /// kept as the node wrote it, json.RawMessage. A redirect is not
  /// followed (rpc/client.go:108-111). A body that is not JSON-RPC is a
  /// transport error whose message leaves the body out, where Go repeats
  /// 200 bytes of it: a block's text holds the witness of every spend in
  /// it.
  Future<({String raw, Object? value})> _call(
    String method,
    List<Object?> params,
  ) async {
    final body = utf8.encode(
      jsonEncode({
        'jsonrpc': '1.0',
        'id': 1,
        'method': method,
        'params': params,
      }),
    );
    final int status;
    final List<int> bytes;
    try {
      (status, bytes) = await _exchange(body).timeout(timeout);
    } on Object catch (e) {
      throw SwapException(
        SwapErrorKind.transient,
        '$method: send request',
        cause: RpcTransportError(e),
      );
    }
    if (status == HttpStatus.unauthorized || status == HttpStatus.forbidden) {
      throw RpcUnauthorized(status);
    }
    final Map<String, Object?> reply;
    final Map<String, String> raw;
    RpcError? error;
    try {
      final read = readJsonObject(utf8.decode(bytes));
      reply = read.value;
      raw = read.raw;
      final printed = reply['error'];
      if (printed != null) {
        final o = _objectOf(printed, 'error');
        error = RpcError(
          _int64(o['code'], 'code'),
          _string(o['message'], 'message'),
        );
      }
    } on FormatException catch (e) {
      throw SwapException(
        SwapErrorKind.transient,
        '$method: parse response (status $status)',
        cause: RpcTransportError(e),
      );
    }
    final e = error;
    if (e != null) {
      throw switch (e.code) {
        codeInWarmup || codeClientInInitialDownload => SwapException(
          SwapErrorKind.transient,
          method,
          cause: e,
        ),
        codeTransactionAlreadyInChain => e,
        _ => SwapException(SwapErrorKind.permanent, method, cause: e),
      };
    }
    final result = raw['result'];
    if (result == null) {
      throw FormatException('$method: the reply holds no result');
    }
    return (raw: result, value: reply['result']);
  }

  Future<(int, List<int>)> _exchange(List<int> body) async {
    final request = await _http.postUrl(_uri);
    request.followRedirects = false;
    // A connection per call: the node may close an idle one under a reuse.
    request.persistentConnection = false;
    request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    request.headers.set(HttpHeaders.authorizationHeader, _auth);
    request.contentLength = body.length;
    request.add(body);
    final response = await request.close();
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
    }
    return (response.statusCode, bytes);
  }

  /// Client.GetBlockchainInfo (rpc/client.go:957-985), with the activation
  /// heights read as ActivationHeights.UnmarshalJSON reads them
  /// (rpc/client.go:998-1016): a member that is no object is none, and a
  /// name is kept only when its height is an integer in digits alone that
  /// an int64 holds.
  @override
  Future<BlockchainInfo> getBlockchainInfo() async {
    final r = await _call('getblockchaininfo', const []);
    final o = r.value == null
        ? const <String, Object?>{}
        : _objectOf(r.value, 'getblockchaininfo');
    final heights = <String, int>{};
    final printed = o['activation_heights'];
    if (printed is Map<String, Object?>) {
      printed.forEach((name, height) {
        final h = height is JsonNumber ? height.asInt : null;
        if (h != null) heights[name] = h;
      });
    }
    return BlockchainInfo(
      chain: _string(o['chain'], 'chain'),
      blocks: _int64(o['blocks'], 'blocks'),
      headers: _int64(o['headers'], 'headers'),
      bestBlockHash: _string(o['bestblockhash'], 'bestblockhash'),
      initialSync: _bool(o['initialblockdownload'], 'initialblockdownload'),
      activationHeights: heights,
    );
  }

  /// Client.GetTxOut (rpc/client.go:565-581): null where the result is
  /// null, the value read exactly from the decimal the node prints
  /// (TxOut.UnmarshalJSON, rpc/client.go:599-614).
  @override
  Future<TxOut?> getTxOut(String txid, int vout, bool includeMempool) async {
    final r = await _call('gettxout', [txid, vout, includeMempool]);
    if (r.raw == 'null') return null;
    final o = _objectOf(r.value, 'gettxout');
    final script = o['scriptPubKey'] == null
        ? const <String, Object?>{}
        : _objectOf(o['scriptPubKey'], 'scriptPubKey');
    return TxOut(
      bestBlock: _string(o['bestblock'], 'bestblock'),
      confirmations: _int64(o['confirmations'], 'confirmations'),
      value: parseSoq(_numberText(o['value'], 'value')),
      scriptPubKeyHex: _string(script['hex'], 'hex'),
      coinbase: _bool(o['coinbase'], 'coinbase'),
    );
  }

  /// Client.Broadcast (rpc/client.go:363-401): the node's id must be
  /// [txid] ([RpcTxIdMismatch] otherwise, a null result included); an
  /// already mined transaction (-27) is [txid]; a lost reply is resolved
  /// with [knowsTransaction], and is [SwapErrorKind.unknownOutcome] unless
  /// the node knows the id.
  @override
  Future<String> broadcast(String rawTxHex, String txid) async {
    if (txid.isEmpty) {
      throw const SwapException(
        SwapErrorKind.permanent,
        'broadcast: txid is required',
      );
    }
    final ({String raw, Object? value}) r;
    try {
      r = await _call('sendrawtransaction', [rawTxHex]);
    } on RpcError catch (e) {
      if (e.code == codeTransactionAlreadyInChain) return txid;
      rethrow;
    } on SwapException catch (e) {
      if (e.cause is! RpcTransportError) rethrow;
      bool known;
      try {
        known = await knowsTransaction(txid);
      } on Object {
        known = false;
      }
      if (known) return txid;
      throw SwapException(
        SwapErrorKind.unknownOutcome,
        'broadcast of $txid',
        cause: e,
      );
    }
    if (r.raw == 'null') throw RpcTxIdMismatch('', txid);
    final got = r.value;
    if (got is! String) {
      throw const FormatException('broadcast: parse txid');
    }
    if (got != txid) throw RpcTxIdMismatch(got, txid);
    return txid;
  }

  /// Client.KnowsTransaction (rpc/client.go:407-421): getrawtransaction,
  /// then gettxout on output 0.
  Future<bool> knowsTransaction(String txid) async {
    try {
      await _call('getrawtransaction', [txid]);
      return true;
    } on SwapException catch (e) {
      if (e.isKind(SwapErrorKind.transient)) rethrow;
    } on RpcError {
      // Neither kind: ask the coin record below, as Go does.
    }
    return await getTxOut(txid, 0, true) != null;
  }

  /// Client.GetBlockHash (rpc/client.go:831-842).
  @override
  Future<String> getBlockHash(int height) async {
    final r = await _call('getblockhash', [height]);
    return _string(r.value, 'getblockhash');
  }

  /// Client.GetBlock (rpc/client.go:948-954): the result's text as the
  /// node wrote it.
  @override
  Future<String> getBlock(String hash, int verbosity) async {
    final r = await _call('getblock', [hash, verbosity]);
    return r.raw;
  }

  /// Client.FeeRateShorsPerVB (rpc/client.go:756-792): estimatesmartfee
  /// at [confTarget], its SOQ a kilobyte read exactly and rounded up to
  /// shors a virtual byte, held to [recommendedFeeRate] and the ceiling of
  /// [limits]. A rate printed with a minus sign, as a node with no estimate
  /// prints -1, is the floor with [FeeEstimate.fallback] set and no node
  /// rate.
  @override
  Future<FeeEstimate> feeRateShorsPerVB(int confTarget) async {
    const floor = recommendedFeeRate;
    final ceiling = limits.maxFeeRateShorsPerVB;
    if (ceiling < floor) {
      throw SwapException(
        SwapErrorKind.permanent,
        'the ceiling $ceiling is below the floor $floor',
      );
    }
    final r = await _call('estimatesmartfee', [confTarget]);
    final o = r.value == null
        ? const <String, Object?>{}
        : _objectOf(r.value, 'estimatesmartfee');
    final rate = _numberText(o['feerate'], 'feerate');
    final blocks = _int64(o['blocks'], 'blocks');
    if (rate.startsWith('-')) {
      return const FeeEstimate(rate: floor, fallback: true);
    }
    final perKB = parseSoq(rate);
    var nodeRate = perKB ~/ 1000;
    if (perKB % 1000 != 0) nodeRate++;
    if (nodeRate < floor) {
      return FeeEstimate(
        rate: floor,
        nodeRate: nodeRate,
        blocks: blocks,
        clamped: true,
      );
    }
    if (nodeRate > ceiling) {
      return FeeEstimate(
        rate: ceiling,
        nodeRate: nodeRate,
        blocks: blocks,
        clamped: true,
      );
    }
    return FeeEstimate(rate: nodeRate, nodeRate: nodeRate, blocks: blocks);
  }

  /// Client.GetMempoolEntry (rpc/client.go:441-455): null on the node's
  /// -5, the mempool does not hold [txid].
  @override
  Future<MempoolEntry?> getMempoolEntry(String txid) async {
    final ({String raw, Object? value}) r;
    try {
      r = await _call('getmempoolentry', [txid]);
    } on SwapException catch (e) {
      final cause = e.cause;
      if (cause is RpcError && cause.code == codeInvalidAddressOrKey) {
        return null;
      }
      rethrow;
    }
    return _mempoolEntry(r.value, 'getmempoolentry');
  }

  /// Client.MempoolSpender (rpc/client.go:509-556): every entry of
  /// getrawmempool of [minSize] virtual bytes or more, in the order of
  /// their ids, read with getrawtransaction for an input that spends
  /// [txid]:[vout], the id compared without case. An entry that left the
  /// mempool between the two reads (-5) is passed over.
  @override
  Future<MempoolSpend?> mempoolSpender(
    String txid,
    int vout,
    int minSize,
  ) async {
    final r = await _call('getrawmempool', [true]);
    final pool = r.value == null
        ? const <String, Object?>{}
        : _objectOf(r.value, 'getrawmempool');
    final ids = pool.keys.toList()..sort();
    for (final id in ids) {
      final entry = _mempoolEntry(pool[id], 'getrawmempool entry $id');
      if (entry.size < minSize) continue;
      final ({String raw, Object? value}) t;
      try {
        t = await _call('getrawtransaction', [id, 1]);
      } on SwapException catch (e) {
        final cause = e.cause;
        if (cause is RpcError && cause.code == codeInvalidAddressOrKey) {
          continue;
        }
        rethrow;
      }
      final decoded = t.value == null
          ? const <String, Object?>{}
          : _objectOf(t.value, 'getrawtransaction $id');
      final vin = decoded['vin'];
      if (vin != null && vin is! List<Object?>) {
        throw FormatException('parse getrawtransaction $id: vin');
      }
      for (final input in (vin as List<Object?>?) ?? const <Object?>[]) {
        final i = input == null
            ? const <String, Object?>{}
            : _objectOf(input, 'vin');
        if (equalsIgnoringAsciiCase(_string(i['txid'], 'txid'), txid) &&
            _uint32(i['vout'], 'vout') == vout) {
          return MempoolSpend(
            txid: id,
            hex: _string(decoded['hex'], 'hex'),
            entry: entry,
          );
        }
      }
    }
    return null;
  }
}

/// parseMempoolEntry (rpc/client.go:459-490): the sizes and the
/// descendants' fees as integers, which must be there; the fees in SOQ read
/// exactly, the modified fee with a sign.
MempoolEntry _mempoolEntry(Object? v, String name) {
  final o = v == null ? const <String, Object?>{} : _objectOf(v, name);
  int? need(String key) {
    final value = o[key];
    if (value == null) return null;
    return _int64(value, key);
  }

  final size = need('size');
  final count = need('descendantcount');
  final descendantSize = need('descendantsize');
  final descendantFees = need('descendantfees');
  if (size == null ||
      count == null ||
      descendantSize == null ||
      descendantFees == null) {
    throw FormatException('$name: a size, count or fee is missing');
  }
  final fee = parseSoq(_numberText(o['fee'], 'fee'));
  var modifiedText = _numberText(o['modifiedfee'], 'modifiedfee');
  final negative = modifiedText.startsWith('-');
  if (negative) modifiedText = modifiedText.substring(1);
  final modified = parseSoq(modifiedText);
  return MempoolEntry(
    size: size,
    fee: fee,
    modifiedFee: negative ? -modified : modified,
    descendantCount: count,
    descendantSize: descendantSize,
    descendantFees: descendantFees,
  );
}

/// types.ParseSOQ (types/amount.go:25-67): a decimal SOQ figure as the node
/// prints it, in shors, through no double. An integer part of digits, and
/// at most eight fraction digits after a point; no sign, no exponent, and
/// nothing above 2^63 - 1 shors. Throws a [FormatException], Go's
/// types.ErrAmountFormat.
int parseSoq(String s) {
  FormatException bad([String why = '']) =>
      FormatException('types: not a decimal SOQ amount: "$s"$why');
  const maxInt64 = 0x7fffffffffffffff;
  var whole = s;
  var frac = '';
  final point = s.indexOf('.');
  if (point >= 0) {
    whole = s.substring(0, point);
    frac = s.substring(point + 1);
    if (frac.isEmpty || frac.length > 8) throw bad();
  }
  if (whole.isEmpty) throw bad();
  var soq = 0;
  for (final c in whole.codeUnits) {
    if (c < 0x30 || c > 0x39) throw bad();
    final d = c - 0x30;
    if (soq > (maxInt64 - d) ~/ 10) throw bad(' exceeds MaxInt64 shors');
    soq = soq * 10 + d;
  }
  if (soq > maxInt64 ~/ shorsPerSoq) throw bad(' exceeds MaxInt64 shors');
  final shors = soq * shorsPerSoq;
  var fracShors = 0;
  for (var i = 0; i < 8; i++) {
    fracShors *= 10;
    if (i < frac.length) {
      final c = frac.codeUnitAt(i);
      if (c < 0x30 || c > 0x39) throw bad();
      fracShors += c - 0x30;
    }
  }
  if (shors > maxInt64 - fracShors) throw bad(' exceeds MaxInt64 shors');
  return shors + fracShors;
}

/// A JSON number as the node wrote it, its text kept: Go's json.Number.
final class JsonNumber {
  const JsonNumber(this.text);

  final String text;

  static final RegExp _integer = RegExp(r'^-?[0-9]+$');

  /// The number as Go decodes it into an int64: written in digits alone,
  /// with a sign or none, and held by 64 bits. Null for any other.
  int? get asInt => _integer.hasMatch(text) ? int.tryParse(text) : null;

  @override
  String toString() => text;
}

// The decoding of one field as Go decodes a JSON value into a typed field
// of a struct: a null leaves the zero value, another type is refused.

Map<String, Object?> _objectOf(Object? v, String name) {
  if (v is Map<String, Object?>) return v;
  throw FormatException('json: $name is not an object');
}

String _string(Object? v, String name) {
  if (v == null) return '';
  if (v is String) return v;
  throw FormatException('json: $name is not a string');
}

bool _bool(Object? v, String name) {
  if (v == null) return false;
  if (v is bool) return v;
  throw FormatException('json: $name is not a bool');
}

int _int64(Object? v, String name) {
  if (v == null) return 0;
  final n = v is JsonNumber ? v.asInt : null;
  if (n == null) throw FormatException('json: $name is not an int64');
  return n;
}

int _uint32(Object? v, String name) {
  final n = _int64(v, name);
  if (n < 0 || n > 0xffffffff) {
    throw FormatException('json: $name is not a uint32');
  }
  return n;
}

/// The text of a number read into a json.Number: '' for a null.
String _numberText(Object? v, String name) {
  if (v == null) return '';
  if (v is JsonNumber) return v.text;
  throw FormatException('json: $name is not a number');
}

/// [text], a JSON object, read with each number kept as a [JsonNumber],
/// and the text of each of its members' values as it stands in [text]: the
/// json.RawMessage of a member. A key written twice keeps its last value.
/// Throws a [FormatException] that repeats none of [text].
({Map<String, Object?> value, Map<String, String> raw}) readJsonObject(
  String text,
) {
  final reader = _JsonReader(text);
  reader.space();
  if (reader.at >= text.length || text.codeUnitAt(reader.at) != 0x7b) {
    throw const FormatException('json: the reply is not an object');
  }
  final raw = <String, String>{};
  final value = reader.object(raw);
  reader.space();
  if (reader.at != text.length) {
    throw FormatException('json: text after the reply', null, reader.at);
  }
  return (value: value, raw: raw);
}

final class _JsonReader {
  _JsonReader(this.text);

  final String text;
  int at = 0;

  static final RegExp _hex4 = RegExp(r'^[0-9a-fA-F]{4}$');

  static final RegExp _number = RegExp(
    r'-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?',
  );

  Never fail(String what) => throw FormatException('json: $what', null, at);

  void space() {
    while (at < text.length) {
      final c = text.codeUnitAt(at);
      if (c != 0x20 && c != 0x09 && c != 0x0a && c != 0x0d) return;
      at++;
    }
  }

  void expect(int c) {
    space();
    if (at >= text.length || text.codeUnitAt(at) != c) {
      fail('want ${String.fromCharCode(c)}');
    }
    at++;
  }

  Object? value() {
    space();
    if (at >= text.length) fail('unexpected end');
    switch (text.codeUnitAt(at)) {
      case 0x7b:
        return object(null);
      case 0x5b:
        return array();
      case 0x22:
        return string();
      case 0x74:
        return literal('true', true);
      case 0x66:
        return literal('false', false);
      case 0x6e:
        return literal('null', null);
    }
    final m = _number.matchAsPrefix(text, at);
    if (m == null) fail('not a value');
    at = m.end;
    return JsonNumber(m[0]!);
  }

  Object? literal(String word, Object? value) {
    if (!text.startsWith(word, at)) fail('not a value');
    at += word.length;
    return value;
  }

  /// The object at [at], its members' texts put in [raw] when given.
  Map<String, Object?> object(Map<String, String>? raw) {
    at++;
    final map = <String, Object?>{};
    space();
    if (at < text.length && text.codeUnitAt(at) == 0x7d) {
      at++;
      return map;
    }
    while (true) {
      space();
      if (at >= text.length || text.codeUnitAt(at) != 0x22) fail('want a key');
      final key = string();
      expect(0x3a);
      space();
      final start = at;
      map[key] = value();
      raw?[key] = text.substring(start, at);
      space();
      if (at < text.length && text.codeUnitAt(at) == 0x2c) {
        at++;
        continue;
      }
      expect(0x7d);
      return map;
    }
  }

  List<Object?> array() {
    at++;
    final list = <Object?>[];
    space();
    if (at < text.length && text.codeUnitAt(at) == 0x5d) {
      at++;
      return list;
    }
    while (true) {
      list.add(value());
      space();
      if (at < text.length && text.codeUnitAt(at) == 0x2c) {
        at++;
        continue;
      }
      expect(0x5d);
      return list;
    }
  }

  String string() {
    at++;
    final units = <int>[];
    while (true) {
      if (at >= text.length) fail('unterminated string');
      final c = text.codeUnitAt(at++);
      if (c == 0x22) return String.fromCharCodes(units);
      if (c < 0x20) fail('a control character in a string');
      if (c != 0x5c) {
        units.add(c);
        continue;
      }
      if (at >= text.length) fail('unterminated string');
      final e = text.codeUnitAt(at++);
      switch (e) {
        case 0x22 || 0x5c || 0x2f:
          units.add(e);
        case 0x62:
          units.add(0x08);
        case 0x66:
          units.add(0x0c);
        case 0x6e:
          units.add(0x0a);
        case 0x72:
          units.add(0x0d);
        case 0x74:
          units.add(0x09);
        case 0x75:
          final digits = at + 4 <= text.length
              ? text.substring(at, at + 4)
              : '';
          if (!_hex4.hasMatch(digits)) fail('a \\u escape of no four digits');
          units.add(int.parse(digits, radix: 16));
          at += 4;
        default:
          fail('an unknown escape');
      }
    }
  }
}
