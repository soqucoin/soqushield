/// A Soqucoin network as the SDK names it, types/types.go:30-111. Ports and
/// hosts are not here: the package makes no connection of its own.
final class SoqNetwork {
  const SoqNetwork({
    required this.name,
    required this.chainId,
    required this.genesisHash,
    required this.hrp,
    required this.coinbaseMaturity,
  });

  /// The SDK's name: mainnet, stagenet or regtest.
  final String name;

  /// The node's own name for the chain, as `getblockchaininfo` reports it.
  final String chainId;

  /// The hash of block 0, lower-case hex, as the node's chainparams.cpp
  /// asserts it.
  final String genesisHash;

  /// The prefix of the network's addresses. Mainnet and regtest share `sq`,
  /// so an address alone never says which of the two it is for.
  final String hrp;

  /// The confirmations a coinbase output needs before consensus lets it be
  /// spent.
  final int coinbaseMaturity;

  static const SoqNetwork mainnet = SoqNetwork(
    name: 'mainnet',
    chainId: 'main',
    genesisHash:
        '0d828600816cbd7c23789660b53f90cb6ec7ff85540698e13845eb2d2f0486a8',
    hrp: 'sq',
    coinbaseMaturity: 288,
  );

  static const SoqNetwork stagenet = SoqNetwork(
    name: 'stagenet',
    chainId: 'stagenet',
    genesisHash:
        '97df3ae79eaf5623c0feecfa1079439f8acdfea06a0f2acb4ef63c6b9ad91bb0',
    hrp: 'ssq',
    coinbaseMaturity: 288,
  );

  static const SoqNetwork regtest = SoqNetwork(
    name: 'regtest',
    chainId: 'regtest',
    genesisHash:
        '3d2160a3b5dc4a9d62e7e66a295f70313ac808440ef7400d6c0772171ce973a5',
    hrp: 'sq',
    coinbaseMaturity: 60,
  );

  /// The three networks, in the SDK's order.
  static const List<SoqNetwork> all = [mainnet, stagenet, regtest];

  @override
  String toString() => 'SoqNetwork($name)';
}

/// The genesis hashes of the networks whose prefix is [hrp]: two for `sq`,
/// one for `ssq`, none for any other string (types.GenesisHashesForHRP).
List<String> genesisHashesForHrp(String hrp) => [
  for (final n in SoqNetwork.all)
    if (n.hrp == hrp) n.genesisHash,
];

/// Whether [hrp] is the prefix of one of the networks, written exactly as
/// the network writes it. A network has a genesis hash; a prefix that has
/// none belongs to no network.
bool isNetworkPrefix(String hrp) => genesisHashesForHrp(hrp).isNotEmpty;
