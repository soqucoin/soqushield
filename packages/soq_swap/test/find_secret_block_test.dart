// Not in the Go tests: findSecret reads the JSON text of getblock as Go's
// json.Unmarshal reads it into the block struct of htlc/node.go:863-873 at
// SDK 6f003755e. Each case below gives the answer htlc.FindSecret gives for
// the same text on the same node, run against the SDK at that commit: keys
// matched in any case and through the Kelvin sign and the long s, a null
// that leaves a string or a number as it was and empties a list, an array
// read into the elements of the one before it, and a value of another type
// refused. A refusal of the text never prints the text.
import 'dart:convert';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/fake_node.dart';
import 'support/funding.dart';
import 'support/matchers.dart';

/// A spend of the bench's outpoint, 'spender-a', whose witness shows the
/// secret. `{F}` is the outpoint's id and `{S}` the secret in hex.
const String spendA =
    '{"txid":"spender-a","vin":[{"txid":"{F}","vout":1,'
    '"txinwitness":["{S}"]}]}';

/// One case: the text of block 7, the height the search starts at, the
/// output index searched for, and the answer: the secret with [spender]
/// when [kind] is null, else a refusal of [kind] that names [spender].
typedef BlockCase = ({
  String name,
  String text,
  int from,
  int vout,
  SwapErrorKind? kind,
  String spender,
});

BlockCase found(String name, String text, String spender, {int vout = 1}) =>
    (name: name, text: text, from: 7, vout: vout, kind: null, spender: spender);

BlockCase refused(
  String name,
  String text,
  SwapErrorKind kind, {
  int from = 7,
  String spender = '',
}) =>
    (name: name, text: text, from: from, vout: 1, kind: kind, spender: spender);

/// The text of a block with one transaction that spends the outpoint
/// through the input [vin].
String oneInput(String vin) => '{"tx":[{"txid":"spender-a","vin":[$vin]}]}';

void main() {
  test('TestFindSecretReadsABlockAsGoDecodesIt', () async {
    final cases = <BlockCase>[
      refused('a block of null', 'null', SwapErrorKind.noSpend),
      refused(
        'a vout of 2^32',
        oneInput('{"txid":"{F}","vout":4294967296,"txinwitness":["{S}"]}'),
        SwapErrorKind.nodeReply,
      ),
      found(
        'a vout of 0xffffffff',
        oneInput('{"txid":"{F}","vout":4294967295,"txinwitness":["{S}"]}'),
        'spender-a',
        vout: 0xffffffff,
      ),
      refused(
        'a vout below zero',
        oneInput('{"txid":"{F}","vout":-1,"txinwitness":["{S}"]}'),
        SwapErrorKind.nodeReply,
      ),
      refused(
        'a vout written with a fraction',
        oneInput('{"txid":"{F}","vout":1.0,"txinwitness":["{S}"]}'),
        SwapErrorKind.nodeReply,
      ),
      refused(
        'a vout written with an exponent',
        oneInput('{"txid":"{F}","vout":1e0,"txinwitness":["{S}"]}'),
        SwapErrorKind.nodeReply,
      ),
      refused(
        'a vout written as a string',
        oneInput('{"txid":"{F}","vout":"1","txinwitness":["{S}"]}'),
        SwapErrorKind.nodeReply,
      ),
      found('the key Tx', '{"Tx":[$spendA]}', 'spender-a'),
      found(
        'the key TXINWITNESS',
        oneInput('{"txid":"{F}","vout":1,"TXINWITNESS":["{S}"]}'),
        'spender-a',
      ),
      refused(
        'previousblockhash spelled with the Kelvin sign',
        r'{"tx":[],"previousblocKhash":"elsewhere"}',
        SwapErrorKind.tipMoved,
        from: 6,
      ),
      found(
        'txinwitness spelled with the long s',
        oneInput(r'{"txid":"{F}","vout":1,"txinwitneſs":["{S}"]}'),
        'spender-a',
      ),
      found(
        'a null txid after the txid',
        oneInput('{"txid":"{F}","TXID":null,"vout":1,"txinwitness":["{S}"]}'),
        'spender-a',
      ),
      found(
        'a null vout after the vout',
        oneInput('{"txid":"{F}","vout":1,"VOUT":null,"txinwitness":["{S}"]}'),
        'spender-a',
      ),
      refused(
        'a null previousblockhash after the previousblockhash',
        '{"tx":[],"PreviousBlockHash":null}',
        SwapErrorKind.noSpend,
        from: 6,
      ),
      found(
        'a null transaction read into a transaction',
        '{"tx":[$spendA],"TX":[null]}',
        'spender-a',
      ),
      found(
        'a null input read into an input',
        '{"tx":[{"txid":"spender-a","vin":[{"txid":"{F}","vout":1,'
            '"txinwitness":["{S}"]}],"VIN":[null]}]}',
        'spender-a',
      ),
      refused(
        'a null list of transactions after the list',
        '{"tx":[$spendA],"TX":null}',
        SwapErrorKind.noSpend,
      ),
      refused(
        'a null witness after the witness',
        oneInput(
          '{"txid":"{F}","vout":1,"txinwitness":["{S}"],"TXINWITNESS":null}',
        ),
        SwapErrorKind.noWitness,
        spender: 'spender-a',
      ),
      found(
        'an array read into the one before it',
        '{"tx":[$spendA],"TX":[{"txid":"spender-b"}]}',
        'spender-b',
      ),
      found(
        'an array read into a longer one cut short before',
        '{"tx":[{"txid":"spender-c"},$spendA],"TX":[{"txid":"spender-d"}],'
            '"Tx":[{"txid":"spender-e"},{"txid":"spender-f"}]}',
        'spender-f',
      ),
      refused(
        'an empty array after a full one',
        '{"tx":[$spendA],"TX":[]}',
        SwapErrorKind.noSpend,
      ),
      refused(
        'an object for the transactions',
        '{"tx":{}}',
        SwapErrorKind.nodeReply,
      ),
      refused(
        'a string for the inputs',
        '{"tx":[{"txid":"x","vin":"x"}]}',
        SwapErrorKind.nodeReply,
      ),
    ];
    for (final c in cases) {
      final b = await Bench.create();
      b.at(8);
      final text = c.text
          .replaceAll('{F}', b.funded.txid)
          .replaceAll('{S}', bytesToHex(b.preimage));
      b.node.blocks = {6: blockJson(), 7: text, 8: blockJson()};
      final call = findSecret(b.node, b.p, b.funded.txid, c.vout, c.from);
      final kind = c.kind;
      if (kind == null) {
        final got = await call;
        expect(
          got.secret,
          b.preimage,
          reason: '${c.name}: the secret from the spend',
        );
        expect(got.spender, c.spender, reason: '${c.name}: the spender');
        continue;
      }
      final e = await refusal(call);
      expect(
        e.isKind(kind) && e.spender == c.spender,
        isTrue,
        reason:
            '${c.name}: got "${e.spender}" and $e, want $kind and '
            '"${c.spender}"',
      );
    }

    // A refusal of the text prints neither the block nor the item it read:
    // a block holds the witness of every spend in it.
    final b = await Bench.create();
    b.at(8);
    final secret = bytesToHex(b.preimage);
    for (final (name, text, spender, shown) in [
      (
        'a block cut short',
        '{"tx":[{"txid":"marker-of-the-block"',
        '',
        'marker-of-the-block',
      ),
      (
        'a witness item that is not hex',
        oneInput(
          '{"txid":"${b.funded.txid}","vout":1,"txinwitness":["zz$secret"]}',
        ),
        'spender-a',
        secret,
      ),
    ]) {
      b.node.blocks = {7: text, 8: blockJson()};
      final e = await refusal(
        findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 7),
      );
      expect(
        e.isKind(SwapErrorKind.nodeReply) && e.spender == spender,
        isTrue,
        reason: '$name: got "${e.spender}" and $e',
      );
      expect(
        e.toString(),
        isNot(contains(shown)),
        reason: '$name: the refusal prints what it read',
      );
    }
  });

  // Not in the Go tests: a refusal of a block's text or of a witness item
  // has the decoder's refusal as its cause, with the decoder's message and
  // offset and without the text it read. The text is cut short, gives an
  // object for the transactions, or holds a witness item with a character
  // that is not a hex digit or with a digit more.
  test('TestFindSecretRefusalKeepsTheDecodersMessage', () async {
    final b = await Bench.create();
    b.at(8);
    final secret = bytesToHex(b.preimage);
    // A space after the brace: the fake node serves this text as it is.
    const cut = '{ "tx":[{"txid":"marker-of-the-block"';
    FormatException decoder() {
      try {
        jsonDecode(cut);
      } on FormatException catch (e) {
        return e;
      }
      fail('the text cut short was read');
    }

    final json = decoder();
    String item(String digits) => oneInput(
      '{"txid":"${b.funded.txid}","vout":1,"txinwitness":["$digits"]}',
    );
    for (final (name, text, spender, message, offset) in [
      ('a block cut short', cut, '', json.message, json.offset),
      (
        'an object for the transactions',
        '{"tx":{}}',
        '',
        'json: cannot read a object as tx',
        null,
      ),
      (
        'a witness item that is not hex',
        item('${secret}zz'),
        'spender-a',
        'not a hex digit',
        secret.length,
      ),
      (
        'a witness item with a digit more',
        item('${secret}0'),
        'spender-a',
        'a hex string has an even number of digits',
        null,
      ),
    ]) {
      b.node.blocks = {7: text, 8: blockJson()};
      final e = await refusal(
        findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 7),
      );
      expect(
        e.isKind(SwapErrorKind.nodeReply) && e.spender == spender,
        isTrue,
        reason: '$name: got "${e.spender}" and $e',
      );
      expect(
        e.cause,
        isA<FormatException>()
            .having((c) => c.message, 'message', message)
            .having((c) => c.offset, 'offset', offset),
        reason: name,
      );
      printsNoRunOf(name, e, {'the secret': secret, 'the block': text});
    }
  });
}
