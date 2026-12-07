// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @title What a Kalos Launch factory calls on the launch hook (KalosLaunchHook)
/// @notice A launch picks its pool's terms once, in its LaunchParams (so in coinId: every chain of the coin opens with
///         the same terms, whoever sends its launch). The factory hands them to the hook with createPool, which creates
///         the pool and adds the coin's locked seed position itself: no one else can create a pool on the hook.
interface IKalosLaunchHook {
    /// @notice A launch's terms (Montra's schema). Fixed for the pool's life, except that a lone wallet recipient may
    ///         lower the fee to its tier's floor and lock it (never raise it).
    /// @param tier 0..4: the level 1%, 2%, 3%, 5% or 10% (tierOf), always the opening fee's own: the lowest level at or
    ///        above initialFee (1% is tier 0, 1.1-2% tier 1, above 2% to 3% tier 2, above 3% to 5% tier 3, above 5% to
    ///        10% tier 4); any other tier is InvalidTier. It sets the pool's floor (the lowest the lever may lower the
    ///        fee to) and its LP fee. Kalos's part is 0.4% of every trade (PROTOCOL_FEE; only ever lowered).
    ///        From the pool's LP line on (the price 10 minutes in all past 49,600 ticks above the opening), Uniswap's own
    ///        LP fee of 0.1/0.3/0.5/1/1% is carved out of the fee for in-range liquidity. The rest is the recipients'.
    /// @param initialFee The fee every trade pays from the pool's opening, in pips, the same on buys and sells, in the
    ///        pair token: 1%, or any fee from 1.1% to 10% (no tier's floor takes the gap between; else InvalidFee, checked
    ///        after a tier past 4's InvalidTier and before a tier not the fee's own, InvalidTier: audit W13-I1). Show this
    ///        fee, then the pool's fee now, never the tier's level: a 2.5% pool is in the 3% tier (audit W13-I9). For a
    ///        lone wallet recipient, a fee below its tier's is the same pool as launching at the tier and lowering at once.
    /// @param antiSnipeFee Optional (0: off). The fee a buy pays at the pool's first second, in pips, above the tier and
    ///        at most 99%; it falls in a straight line, per second, to the pool's fee over antiSnipeSeconds. Sells, and the
    ///        factory's own buys in the launch transaction, pay the pool's fee. Everything above it goes to the
    ///        recipients (Kalos keeps only its 0.4%).
    /// @param antiSnipeSeconds 1 to 1,800 (30 min); 0 when off.
    /// @param recipients 1 to 4 addresses. HOLDERS (address(1)) in a slot means the coin itself (a holder-rewards coin
    ///        shares its slot among its holders). One wallet: the route with the fee lever. Two to four, or HOLDERS:
    ///        the fee is fixed from launch.
    /// @param shares Each recipient's share of the recipients' part, in basis points; together exactly 10,000.
    struct LaunchTerms {
        uint8 tier;
        uint24 initialFee;
        uint24 antiSnipeFee;
        uint16 antiSnipeSeconds;
        address[] recipients;
        uint16[] shares;
    }

    /// @notice Creates the coin's pool on this hook at `sqrtPriceX96` and adds the coin's whole chain share as ONE
    ///         locked position [tickLower, tickUpper] with `liquidity`, owned by this hook, which can never remove it
    ///         (it only collects its fees). The hook pulls the coin it needs from the factory (allowance to the hook).
    ///         The position must be single-sided in the coin. Only an allowed launch factory, once per coin. The key
    ///         must name this hook, the dynamic-fee flag, and the coin on one side (the other: the pair).
    function createPool(
        PoolKey calldata key,
        uint160 sqrtPriceX96,
        address coin,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        LaunchTerms calldata terms
    ) external returns (PoolId id);

    /// @notice Reverts (with the reason) unless every chain's createPool would take these terms for `coin`: the factory
    ///         calls it before it launches anything, on every chain, with `pairs` = the pair of EVERY row of the coin's
    ///         table. It refuses the coin, any of those pairs and any launch chain's PoolManager as a recipient, a
    ///         superset of what each chain's createPool refuses locally, so a launch one chain accepts opens on every
    ///         chain of its table.
    function checkTerms(LaunchTerms calldata terms, address coin, address[] calldata pairs) external view;
}

/// @title What a holder-rewards coin reads from the launch hook
/// @notice The coin is its pool's HOLDERS recipient: it pulls its slot (claim, as the slot's recipient) and shares it
///         among its holders.
interface IKalosLaunchHookHolders {
    /// @notice The coin's pool on this hook, its holders' slot there, and the pair (the currency it is paid in).
    ///         Reverts NoHolderSlot when the coin has no pool here or its pool has no holders' slot.
    function holderSlotOf(address coin) external view returns (PoolId id, uint256 slot, Currency pair);

    /// @notice What a pool's slot is owed now.
    function owed(PoolId id, uint256 slot) external view returns (uint256);

    /// @notice Pays the caller's slots what they are owed, to `to`. The caller must be each slot's recipient.
    function claim(PoolId[] calldata ids, uint256[] calldata slots, address to) external returns (uint256[] memory amounts);
}
