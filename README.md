# KalosLaunchHook

Source of the Uniswap v4 hook behind [Kalos Launch](https://m.kalos.fun), a coin launchpad.

Deployed at the same address on five chains:

**`0x9Ab821DF794d93F985bbA88691684EC4234B65CF`**

| Chain | Chain id | Uniswap v4 PoolManager |
|---|---|---|
| Elysium | 99901 | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` |
| Robinhood Chain | 4663 | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| BNB Chain | 56 | `0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF` |
| Base | 8453 | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |
| HyperEVM | 999 | `0x12D4Fd9C5DeDd00ab8a0bCe2CF0167bbf94b6B1F` |

Pools are created only by the Kalos Launch factory, `0x1331Ede3432dD5E71a0E84921541951624Bad62E` (same address on all five chains).

## What it does

- **Pools.** One pool per coin per chain, against the native coin or USDC. Dynamic-fee key, tick spacing 200.
  `beforeInitialize` refuses everyone: the hook opens the pool itself in `createPool` (called by the factory) and adds
  the coin's supply as one single-sided position that it owns and never removes.
- **Swap fee.** `beforeSwap` / `afterSwap` take the pool's fee through return deltas, always in the pair token, rounded
  up, on buys and sells alike. The fee is set at launch (1% to 10%) and can only go down. Kalos keeps at most 0.4% of
  each trade; the rest goes to the coin's fee recipients.
- **Anti-snipe (optional per coin).** Early buys pay a higher fee (at most 99%) that falls in a straight line to the
  normal fee within at most 30 minutes.
- **LP line.** Uniswap's own LP fee is 0 until the price has spent 600 seconds in total above +49,600 ticks over the
  opening price. Then the hook calls `updateDynamicLPFee` once (0.1% to 1%, taken out of the pool fee).
- **Liquidity.** `afterAddLiquidity` / `afterRemoveLiquidity` are OpenZeppelin Uniswap Hooks v1.2.1
  `LiquidityPenaltyHook` (anti-JIT), with a 600-second window on the timestamp clock. Through the PositionManager, a
  collect or decrease within 600 seconds of an LP's own last add can revert; an `INCREASE_LIQUIDITY` of 0 (max amounts at
  least the penalty) collects net of the penalty.
- **Swaps that revert.** `PastOpening`: a sell that would end below the pool's opening price. `PartialFill`: an
  exact-in buy or exact-out sell cut short by a price limit.
- Swaps need no `hookData`.
- **Owner.** Each chain's owner is a 2-of-2 controller. It can only:
  - allow a launch factory;
  - set Kalos's fee for new pools (max 0.4%);
  - lower a live pool's Kalos fee;
  - change where Kalos's fees go.

  There is no proxy, upgrade, delegatecall or pause. Nothing touches Uniswap's protocol fee.

Hook flags (address bits `0x25CF`):
- beforeInitialize
- afterAddLiquidity, afterRemoveLiquidity
- beforeSwap, afterSwap
- beforeSwapReturnsDelta, afterSwapReturnsDelta
- afterAddLiquidityReturnsDelta, afterRemoveLiquidityReturnsDelta

## Build

```
git clone --recursive https://github.com/fugakux/kalos-launch-hook
cd kalos-launch-hook
forge build
```

Compiler settings are in `foundry.toml`:
- solc 0.8.26
- via-IR
- optimizer, 200 runs
- EVM cancun
- `bytecode_hash = "none"`

The build's creation code hash (keccak256 of `bytecode.object` in `out/KalosLaunchHook.sol/KalosLaunchHook.json`) is
`0xf2fee529b4ed06232b497d301bf5b1c2ffb45cfeeced654f1b52b927abaa9b90`, the build that was deployed.

Constructor: `(IPoolManager manager, address owner, address protocolRecipient)`.

Libraries:
- `lib/v4-core`: Uniswap v4-core at commit `59d3ecf53afa9264a16bba0e38f4c5d2231f80bc` (git submodule; its own
  submodules supply solmate and OpenZeppelin Contracts).
- `lib/oz-uniswap-hooks`: three files from
  [OpenZeppelin/uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks), tag v1.2.1, commit
  `acbd604c409a827f7f98c9517236da860c4fca1a`, copied unmodified (MIT, licence included):

| File | sha256 |
|---|---|
| src/base/BaseHook.sol | `fd2d7369ccff06504da5d819f1a1bbfe55c9674e85c7167cbadaf4549aac1c10` |
| src/general/LiquidityPenaltyHook.sol | `eea41668309c6ddbb81bf8b641a0d92f5f2f8ef1676509957755eff4ad614a6f` |
| src/utils/CurrencySettler.sol | `034486af217540be36d011572dd2e30c4a6a19a9586a6d059f26ba1d5d8ed4f0` |

## Reviews

The hook went through several internal review rounds plus fork tests on all five chains. The "audit" labels in the
code comments refer to those internal rounds. **There has been no external audit.**

## Licence

MIT.
