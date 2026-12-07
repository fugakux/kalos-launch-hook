// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "oz-uniswap-hooks/src/base/BaseHook.sol";
import {LiquidityPenaltyHook} from "oz-uniswap-hooks/src/general/LiquidityPenaltyHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";
import {IKalosLaunchHook, IKalosLaunchHookHolders} from "./IKalosLaunchHook.sol";

/// @dev A coin's own burn (KalosLaunchCoin and its holder variant burn the caller's coins).
interface IBurnable {
    function burn(uint256 amount) external;
}

/// @title KalosLaunchHook
/// @notice The Uniswap v4 hook of Kalos Launch pools, at the same address on every chain, on Montra's fee schema.
///         - Only a launch factory the owner allows can create a pool on it (createPool): the hook initializes the pool
///           and adds the coin's whole chain share as ONE locked position it owns. It never removes it: it can only
///           collect that position's LP fees (harvest). Any other initialize reverts.
///         - Each pool's terms are fixed at launch: its fee (any fee from 1% to 10% on buys and sells, in the pair
///           token: 1%, or 1.1% to 10%) and its tier, which is the fee's own: the lowest 1/2/3/5/10% level at or
///           above it (the tier sets the floor and the LP fee, so one opening fee always means one floor; a lone wallet that lowers keeps
///           its opening tier, so read the tier from pools(id), never from the fee now: audit W13-I12), 1 to 4 recipients with fixed shares (one may be the coin's holders), and an
///           optional anti-snipe buy fee falling per second to the pool's fee. A lone wallet recipient may lower the
///           fee to its tier's floor and lock it; nobody can ever raise a pool's fee or change a share.
///         - Kalos's part is 0.4% of every trade (at most; a live pool's part is only ever lowered), collected by anyone to the
///           protocolRecipient (each chain's fee vault). The recipients get the rest.
///         - The LP line: once the price has spent 600 seconds in all past 49,600 ticks above the opening (about 143x),
///           counted in real seconds between swaps, the pool charges Uniswap's own LP fee (0.1/0.3/0.5/1/1% by tier),
///           carved out of the pool's fee, for in-range liquidity (the locked position and any outside LP). Before the line
///           the LP fee is 0. One-way. The locked position's LP fees: the pair side goes to the recipients, the coin
///           side is burned.
///         - The hook fee is taken in the pair, as this hook's ERC-6909 claims (no token moves during a swap). Each swap
///           only adds to its pool's two running totals (Kalos's, the recipients'); recipients claim from those.
///         - A sell can never take the price below the pool's opening price.
/// @dev Non-upgradeable, no delegatecall, no hookData. Fee math per swap, with h the hook's fee in pips (1e6 = 100%;
///      h = the pool's fee or the anti-snipe fee, less the LP fee once the line is crossed), rounding up, always on the
///      pair (the "fee side"):
///        pair paid in,  exact-in  (specified):   fee = ceil(amountIn  * h / 1e6)          beforeSwap
///        pair paid out, exact-out (specified):   fee = ceil(amountOut * h / (1e6 - h))    beforeSwap
///        pair paid out, exact-in  (unspecified): fee = ceil(poolOut   * h / 1e6)          afterSwap
///        pair paid in,  exact-out (unspecified): fee = ceil(poolIn    * h / (1e6 - h))    afterSwap
///      The two beforeSwap cases fix the fee on the full specified amount, so those swaps are all or nothing (a partial
///      fill reverts, PartialFill). Uniswap's LP fee, past the line, is the pool's own, on its input after the hook's
///      take, so the two compound (h + lp - h * lp / 1e6). Canonical code: OpenZeppelin Uniswap Hooks v1.2.1 BaseHook and
///      LiquidityPenaltyHook (anti-JIT, vendored unmodified; two overrides below), v4-core libraries, OpenZeppelin
///      Ownable2Step and ReentrancyGuard, solmate SafeTransferLib. The fee path is KalosDynamic's
///      creator-pool path (four internal audit rounds).
contract KalosLaunchHook is
    LiquidityPenaltyHook,
    IUnlockCallback,
    IKalosLaunchHook,
    IKalosLaunchHookHolders,
    Ownable2Step,
    ReentrancyGuard
{
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;
    using StateLibrary for IPoolManager;

    /// @notice The permission flags (the low 14 bits of this hook's address must equal them exactly).
    uint160 public constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
        | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG;

    uint24 internal constant PIPS = 1_000_000;
    uint256 internal constant BPS = 10_000;
    /// @notice The most Kalos's part of a trade can be: 0.4%. A live pool's part is only ever lowered
    ///         (lowerProtocolFee); the default for new pools may be set anywhere up to it (setProtocolFee), back up
    ///         included (audit H-L3).
    uint24 public constant PROTOCOL_FEE = 4_000;
    /// @notice The anti-snipe fee starts at most at 99% and lasts at most 30 minutes.
    uint24 public constant MAX_ANTI_SNIPE_FEE = 990_000;
    uint16 public constant MAX_ANTI_SNIPE_SECONDS = 1_800;
    /// @notice At most four recipients per pool.
    uint256 public constant MAX_RECIPIENTS = 4;
    /// @notice A recipient slot naming HOLDERS is paid to the coin itself (a holder-rewards coin shares it).
    address public constant HOLDERS = address(1);
    /// @notice Most pools per claim, push, collect or harvest call.
    uint256 public constant MAX_BATCH = 32;
    /// @dev Gas for the holder-coin check (a coin's immutable hook() costs a few hundred).
    uint256 internal constant HOLDER_CHECK_GAS = 20_000;
    /// @notice The LP line: this many ticks above the opening price (1.0001^49,600 is about 142.6x).
    int24 public constant LP_LINE_TICKS = 49_600;
    /// @notice The time the price must spend past the LP line, in all, before the LP fee starts.
    uint32 public constant LP_LINE_HOLD = 600;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @dev Pool.flags.
    uint8 internal constant COIN_IS_ZERO = 1;
    uint8 internal constant LP_ACTIVE = 2;
    uint8 internal constant FEE_LOCKED = 4;

    /// @dev unlockCallback actions.
    uint8 internal constant ACTION_PAY = 0;
    uint8 internal constant ACTION_SEED = 1;
    uint8 internal constant ACTION_HARVEST = 2;

    /// @dev The swap running now (beforeSwap to afterSwap): its hook fee in pips, plus 1 << 24 when it is a buy.
    bytes32 private constant SWAP_SLOT = bytes32(uint256(keccak256("kalos.launchhook.swap")) - 1);
    /// @dev Per pool, the factory that created it in this transaction (its launch buys skip the anti-snipe fee).
    bytes32 private constant LAUNCH_TX_SLOT = bytes32(uint256(keccak256("kalos.launchhook.launchtx")) - 1);

    /// @dev One slot, read by every swap. coin: the launched token (zero: no pool). fee: the pool's fee now (its terms'
    ///      initialFee, or lower once its lone recipient lowered it). protocolFee: Kalos's part. antiSnipeEnd: when the anti-snipe
    ///      fee is over (zero: none). tier: 0..4. flags: COIN_IS_ZERO (the coin is currency0, so the pair is currency1),
    ///      LP_ACTIVE (the LP line was crossed), FEE_LOCKED (the fee can no longer be lowered).
    struct Pool {
        address coin;
        uint24 fee;
        uint24 protocolFee;
        uint32 antiSnipeEnd;
        uint8 tier;
        uint8 flags;
    }

    /// @dev One slot, read on sells (the opening price), early buys (the anti-snipe terms) and by the lever.
    struct PoolTerms {
        uint160 openSqrtPriceX96;
        uint24 antiSnipeFee;
        uint16 antiSnipeSeconds;
        uint8 recipientCount;
        /// @dev The holders' slot + 1 (0: none).
        uint8 holderSlot;
    }

    /// @dev One slot: the LP line's state until it is crossed, and the locked position's range (for harvest).
    ///      aboveSince: when the price last went (or was last seen) past the line, 0 while it is not past it.
    struct PoolLine {
        int24 lineTick;
        uint32 aboveSince;
        uint32 heldSeconds;
        int24 seedLower;
        int24 seedUpper;
        int24 tickSpacing;
    }

    /// @dev One slot: everything ever booked on a pool, Kalos's part and the recipients' part, in the pair token.
    struct Totals {
        uint128 protocol;
        uint128 recipients;
    }

    struct Recipient {
        address account;
        uint16 share;
    }

    /// @dev A payout: `amount` of `currency` to `to`.
    struct Payout {
        Currency currency;
        address to;
        uint256 amount;
    }

    /// @notice Where collectProtocol pays Kalos's part (each chain's fee vault).
    address public protocolRecipient;
    /// @notice Kalos's part of every trade on pools created from now on, in pips (at most PROTOCOL_FEE).
    uint24 public protocolFee;

    /// @notice The launch factories (contracts) allowed to create pools.
    mapping(address factory => bool allowed) public isLaunchFactory;
    mapping(PoolId id => Pool) public pools;
    mapping(PoolId id => PoolTerms) public poolTerms;
    mapping(PoolId id => PoolLine) public poolLines;
    mapping(PoolId id => Totals) public totals;
    /// @notice Kalos's part of a pool paid out so far.
    mapping(PoolId id => uint256) public protocolPaid;
    mapping(PoolId id => mapping(uint256 slot => Recipient)) internal _recipients;
    /// @notice Each recipient slot's part of a pool paid out so far.
    mapping(PoolId id => mapping(uint256 slot => uint256)) public recipientPaid;
    /// @notice A coin's pool on this hook (one per coin).
    mapping(address coin => PoolId id) public poolOfCoin;
    /// @notice A pool's pair: the currency its fee is taken and paid in.
    mapping(PoolId id => Currency pair) public pairOf;

    event PoolCreated(
        PoolId indexed id,
        address indexed coin,
        address indexed factory,
        Currency pair,
        uint160 sqrtPriceX96,
        uint8 tier,
        uint24 fee,
        uint24 protocolFee,
        uint24 antiSnipeFee,
        uint16 antiSnipeSeconds,
        address[] recipients,
        uint16[] shares
    );
    /// @notice One per swap that paid a fee: the hook's fee in pips it paid (the LP fee is in v4's Swap event), and the
    ///         amount of the pair (Kalos's part included). v4's Swap event leaves this fee out of its amounts.
    event FeeTaken(PoolId indexed id, bool buy, uint24 feePips, uint256 amount, uint256 protocolAmount);
    /// @notice The LP line is crossed for good: from this swap on, the pool charges Uniswap's LP fee `lpFee`.
    event LpFeeActivated(PoolId indexed id, uint24 lpFee, uint32 heldSeconds);
    /// @notice The locked position's LP fees: the pair side booked to the recipients, the coin side burned.
    event SeedHarvested(PoolId indexed id, uint256 pairAmount, uint256 coinBurned);
    event Claimed(
        PoolId indexed id, uint256 indexed slot, address indexed recipient, address to, uint256 amount, address caller
    );
    event ProtocolCollected(PoolId indexed id, address indexed to, uint256 amount, address caller);
    event RecipientChanged(PoolId indexed id, uint256 indexed slot, address indexed previous, address next);
    event FeeLowered(PoolId indexed id, uint24 fee);
    event FeeLocked(PoolId indexed id);
    event ProtocolFeeLowered(PoolId indexed id, uint24 protocolFee);
    event ProtocolFeeSet(uint24 protocolFee);
    event ProtocolRecipientSet(address indexed recipient);
    event LaunchFactorySet(address indexed factory, bool allowed);

    error NotLaunchFactory();
    error PoolCreationRestricted();
    error InvalidAddress();
    error InvalidKey();
    error InvalidTier();
    error InvalidFee();
    error InvalidAntiSnipe();
    error InvalidRecipients();
    error InvalidBatch();
    error NotSingleSided();
    error CoinHasPool(address coin);
    error UnknownPool(PoolId id);
    error NoHolderSlot(address coin);
    error NotHolderCoin(address coin);
    error NotRecipient();
    error FeeIsLocked();
    error PartialFill();
    error PastOpening();
    error RenounceDisabled();

    /// @notice The anti-JIT window, in SECONDS on every chain (audit H-L1): OpenZeppelin's `blockNumberOffset`, read
    ///         against the timestamp clock (`_getBlockNumber` below). An outside LP that removes, or adds again, within
    ///         it of its last add forfeits that share of its LP fees to the liquidity in range. 600 s (audit F-2, founder
    ///         Dec 3: "a 10-minute anti-JIT window"): a JIT bot's side position must park its capital in a memecoin's range
    ///         this long to keep the penalty it catches (LAUNCH-HOOK.md s.4 has the measured shares).
    uint48 public constant ANTI_JIT_SECONDS = 600;

    /// @param manager The chain's PoolManager.
    /// @param owner_ The chain's KalosPermissionController (both guard signers).
    /// @param protocolRecipient_ Where Kalos's part goes (the chain's fee vault).
    constructor(IPoolManager manager, address owner_, address protocolRecipient_)
        BaseHook(manager)
        LiquidityPenaltyHook(ANTI_JIT_SECONDS)
        Ownable(owner_)
    {
        _setProtocolRecipient(protocolRecipient_);
        protocolFee = PROTOCOL_FEE;
        emit ProtocolFeeSet(PROTOCOL_FEE);
    }

    /// @notice This hook's callbacks: OpenZeppelin's LiquidityPenaltyHook (after add/remove liquidity, with their
    ///         deltas: the anti-JIT penalty on outside LPs), and the launch pools' own (beforeInitialize: pools only
    ///         through createPool; before/after swap with deltas: the fee in the pair).
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: true,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: true,
            afterRemoveLiquidityReturnDelta: true
        });
    }

    /// @notice A tier's fee, its floor (the lowest a lone recipient may lower it to) and its LP fee past the LP line,
    ///         in pips: Montra's table. Kalos's 0.4% plus the LP fee never exceed the floor.
    function tierOf(uint8 tier) public pure returns (uint24 fee, uint24 floor, uint24 lpFee) {
        if (tier == 0) return (10_000, 10_000, 1_000);
        if (tier == 1) return (20_000, 11_000, 3_000);
        if (tier == 2) return (30_000, 13_000, 5_000);
        if (tier == 3) return (50_000, 18_000, 10_000);
        if (tier == 4) return (100_000, 18_000, 10_000);
        revert InvalidTier();
    }

    // ------------------------------------------------------------------------------------------- launch factory

    /// @inheritdoc IKalosLaunchHook
    function createPool(
        PoolKey calldata key,
        uint160 sqrtPriceX96,
        address coin,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        LaunchTerms calldata terms
    ) external nonReentrant returns (PoolId id) {
        if (!isLaunchFactory[msg.sender]) revert NotLaunchFactory();
        _checkTerms(terms);
        if (address(key.hooks) != address(this) || key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG) revert InvalidKey();
        bool coinIsZero = Currency.unwrap(key.currency0) == coin;
        if (coin == address(0) || (!coinIsZero && Currency.unwrap(key.currency1) != coin)) revert InvalidKey();
        if (PoolId.unwrap(poolOfCoin[coin]) != bytes32(0)) revert CoinHasPool(coin);
        id = key.toId();

        Currency pair = coinIsZero ? key.currency1 : key.currency0;
        uint256 count = terms.recipients.length;
        address[] memory accounts = new address[](count);
        uint8 holderSlot;
        for (uint256 i; i < count; ++i) {
            address account = terms.recipients[i];
            if (account == HOLDERS) {
                account = coin;
                holderSlot = uint8(i + 1);
            } else if (account == coin || account == Currency.unwrap(pair) || account == address(poolManager)) {
                // Audit C-L1: none of them can claim a wallet slot (the coin pulls only its holders' slot). This
                // chain's own addresses only: checkTerms, which the factory runs first on every chain, refuses all
                // chains' pairs and PoolManagers, so a launch one chain accepts still opens everywhere.
                revert InvalidRecipients();
            }
            accounts[i] = account;
            _recipients[id][i] = Recipient({account: account, share: terms.shares[i]});
        }
        // Audit H-M1: a holders' slot is paid to the coin, which must be able to pull it: only a holder-rewards coin
        // bound to this hook (its hook() answers this address) may have one, else the slot's fees would stay here for
        // good. The coin is the same code at the same address on every chain, so every chain answers alike.
        if (holderSlot != 0 && !_isHolderCoin(coin)) revert NotHolderCoin(coin);
        uint8 flags = coinIsZero ? COIN_IS_ZERO : 0;
        // Splits and the holders' route are fixed from launch; a lone wallet keeps the lever.
        if (count > 1 || holderSlot != 0) flags |= FEE_LOCKED;
        pools[id] = Pool({
            coin: coin,
            fee: terms.initialFee,
            protocolFee: protocolFee,
            antiSnipeEnd: terms.antiSnipeSeconds == 0 ? 0 : uint32(block.timestamp + terms.antiSnipeSeconds),
            tier: terms.tier,
            flags: flags
        });
        poolTerms[id] = PoolTerms({
            openSqrtPriceX96: sqrtPriceX96,
            antiSnipeFee: terms.antiSnipeFee,
            antiSnipeSeconds: terms.antiSnipeSeconds,
            recipientCount: uint8(count),
            holderSlot: holderSlot
        });
        int24 openTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        poolLines[id] = PoolLine({
            lineTick: coinIsZero ? openTick + LP_LINE_TICKS : openTick - LP_LINE_TICKS,
            aboveSince: 0,
            heldSeconds: 0,
            seedLower: tickLower,
            seedUpper: tickUpper,
            tickSpacing: key.tickSpacing
        });
        poolOfCoin[coin] = id;
        pairOf[id] = pair;
        _setLaunchTx(id, msg.sender);

        // The hook initializes the pool itself (v4 does not call a hook's beforeInitialize for its own initialize,
        // and that callback refuses everyone else), then adds the locked position.
        poolManager.initialize(key, sqrtPriceX96);
        poolManager.unlock(
            abi.encode(ACTION_SEED, abi.encode(key, coinIsZero, msg.sender, tickLower, tickUpper, liquidity))
        );

        emit PoolCreated(
            id,
            coin,
            msg.sender,
            pair,
            sqrtPriceX96,
            terms.tier,
            terms.initialFee,
            protocolFee,
            terms.antiSnipeFee,
            terms.antiSnipeSeconds,
            accounts,
            terms.shares
        );
    }

    /// @inheritdoc IKalosLaunchHook
    function checkTerms(LaunchTerms calldata terms, address coin, address[] calldata pairs) external view {
        _checkTerms(terms);
        uint256 count = terms.recipients.length;
        for (uint256 i; i < count; ++i) {
            address account = terms.recipients[i];
            if (account == HOLDERS) continue;
            if (account == coin || account == address(poolManager) || _isLaunchPoolManager(account)) {
                revert InvalidRecipients();
            }
            for (uint256 j; j < pairs.length; ++j) {
                if (account == pairs[j]) revert InvalidRecipients();
            }
        }
    }

    // ------------------------------------------------------------------------------------------- hook callbacks

    /// @dev Nobody but this hook creates pools on it (v4 does not call a hook's beforeInitialize for its own initialize).
    function _beforeInitialize(address, PoolKey calldata, uint160) internal pure override returns (bytes4) {
        revert PoolCreationRestricted();
    }

    /// @dev The swap's hook fee (the anti-snipe fee for an early buy; less the LP fee past the LP line), charged here
    ///      when the pair is the specified side. Counts the time the price spent past the LP line since the last swap,
    ///      and turns Uniswap's LP fee on once it reaches LP_LINE_HOLD (this swap already pays it).
    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        Pool memory pool = pools[id];
        if (pool.coin == address(0)) revert UnknownPool(id);
        bool coinIsZero = pool.flags & COIN_IS_ZERO != 0;
        bool buy = params.zeroForOne != coinIsZero;
        uint24 total = pool.fee;
        if (buy && block.timestamp < pool.antiSnipeEnd && sender != _launchTx(id)) {
            PoolTerms memory terms = poolTerms[id];
            total = _antiSnipeFeeAt(terms.antiSnipeFee, terms.antiSnipeSeconds, pool.fee, pool.antiSnipeEnd, block.timestamp);
        }
        (,, uint24 lpFee) = tierOf(pool.tier);
        if (pool.flags & LP_ACTIVE == 0 && !_countLine(key, id, lpFee)) lpFee = 0;
        uint24 h = total - lpFee;
        _setSwap(h, buy);
        BeforeSwapDelta delta = BeforeSwapDeltaLibrary.ZERO_DELTA;
        // The specified currency is currency0 when exact-in sells currency0 or exact-out buys it.
        bool specifiedIs0 = (params.amountSpecified < 0) == params.zeroForOne;
        if (specifiedIs0 != coinIsZero) {
            // A positive specified delta: the swapper owes the hook `fee`. Exact-in: the pool swaps amountIn - fee.
            // Exact-out: the pool pays out amountOut + fee and the swapper gets amountOut.
            delta = toBeforeSwapDelta(_specifiedFee(params.amountSpecified, h).toInt128(), 0);
        }
        // No LP-fee override: the pool's stored LP fee (0, or the tier's from the LP line on) applies.
        return (IHooks.beforeSwap.selector, delta, 0);
    }

    /// @dev Charges the fee when the pair is the unspecified side; when beforeSwap charged it, checks the pool filled
    ///      the whole swap. A sell must leave the price at or above the opening price. Notes whether the price ends past
    ///      the LP line. Then books the fee: Kalos's part and the recipients' part, as this hook's claims.
    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        Pool memory pool = pools[id];
        (uint24 h, bool buy) = _swap();
        bool coinIsZero = pool.flags & COIN_IS_ZERO != 0;
        // The pool's own delta (before the hook's): its amount of the pair.
        int128 poolAmount = coinIsZero ? delta.amount1() : delta.amount0();
        uint256 fee;
        int128 unspecifiedDelta;
        if (((params.amountSpecified < 0) == params.zeroForOne) != coinIsZero) {
            fee = _specifiedFee(params.amountSpecified, h);
            // The pool must have swapped exactly what beforeSwap asked: -(amountIn - fee) exact-in, amountOut + fee
            // exact-out.
            if (int256(poolAmount) != params.amountSpecified + fee.toInt256()) revert PartialFill();
        } else {
            fee = _hookFeeOf(params.amountSpecified < 0, _abs(poolAmount), h);
            // A positive unspecified delta: the swapper receives `fee` less, or pays `fee` more.
            unspecifiedDelta = fee.toInt128();
        }
        if (!buy || pool.flags & LP_ACTIVE == 0) {
            (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(id);
            if (!buy) {
                uint160 open = poolTerms[id].openSqrtPriceX96;
                if (coinIsZero ? sqrtPriceX96 < open : sqrtPriceX96 > open) revert PastOpening();
            }
            if (pool.flags & LP_ACTIVE == 0) _markLine(id, coinIsZero, tick);
        }
        if (fee != 0) {
            // Kalos's part is protocolFee of the trade (h of it is the hook's whole fee); the rest, an anti-snipe
            // surcharge included, is the recipients'. Rounded down for Kalos.
            uint256 kalos = FullMath.mulDiv(fee, pool.protocolFee, h);
            Totals memory t = totals[id];
            totals[id] = Totals({
                protocol: (uint256(t.protocol) + kalos).toUint128(),
                recipients: (uint256(t.recipients) + (fee - kalos)).toUint128()
            });
            // The mint debits the hook by `fee`; the swap's hook delta credits it by `fee`: they net to zero.
            poolManager.mint(address(this), (coinIsZero ? key.currency1 : key.currency0).toId(), fee);
            emit FeeTaken(id, buy, h, fee, kalos);
        }
        return (IHooks.afterSwap.selector, unspecifiedDelta);
    }

    // ------------------------------------------------------------------------------------------- the LP line

    /// @dev beforeSwap, until the line is crossed: adds the seconds the price has sat past the line since the last swap
    ///      (the price only moves in swaps, so this is exact and counts only real time: a push past the line and back in
    ///      one block or one transaction adds nothing). Once the total reaches LP_LINE_HOLD, turns the pool's LP fee on
    ///      for good. Returns whether it is on.
    function _countLine(PoolKey calldata key, PoolId id, uint24 lpFee) private returns (bool active) {
        PoolLine memory line = poolLines[id];
        if (line.aboveSince == 0) return false;
        uint32 held = line.heldSeconds + uint32(block.timestamp - line.aboveSince);
        line.heldSeconds = held;
        line.aboveSince = uint32(block.timestamp);
        poolLines[id] = line;
        if (held < LP_LINE_HOLD) return false;
        pools[id].flags |= LP_ACTIVE;
        poolManager.updateDynamicLPFee(key, lpFee);
        emit LpFeeActivated(id, lpFee, held);
        return true;
    }

    /// @dev afterSwap, until the line is crossed: notes whether the swap left the price past the line.
    function _markLine(PoolId id, bool coinIsZero, int24 tick) private {
        PoolLine storage line = poolLines[id];
        bool past = coinIsZero ? tick >= line.lineTick : tick <= line.lineTick;
        uint32 since = line.aboveSince;
        if (past && since == 0) line.aboveSince = uint32(block.timestamp);
        else if (!past && since != 0) line.aboveSince = 0;
    }

    // ------------------------------------------------------------------------------------------- the locked position

    /// @notice Collects the locked position's LP fees (only past the LP line is there any): the pair side is booked to
    ///         the pool's recipients, the coin side is burned. Anyone may call it. The position's liquidity never
    ///         changes.
    function harvest(PoolId[] calldata ids) external nonReentrant {
        uint256 count = ids.length;
        if (count == 0 || count > MAX_BATCH) revert InvalidBatch();
        uint256[] memory burned =
            abi.decode(poolManager.unlock(abi.encode(ACTION_HARVEST, abi.encode(ids))), (uint256[]));
        for (uint256 i; i < count; ++i) {
            if (burned[i] == 0) continue;
            address coin = pools[ids[i]].coin;
            // Our coins burn the caller's own coins; a coin without burn sends them to 0x…dEaD instead.
            try IBurnable(coin).burn(burned[i]) {}
            catch {
                SafeTransferLib.safeTransfer(ERC20(coin), DEAD, burned[i]);
            }
        }
    }

    // ------------------------------------------------------------------------------------------- recipients

    /// @inheritdoc IKalosLaunchHookHolders
    function claim(PoolId[] calldata ids, uint256[] calldata slots, address to)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        uint256 count = ids.length;
        if (count == 0 || count > MAX_BATCH || slots.length != count) revert InvalidBatch();
        _checkPayee(to);
        Payout[] memory payouts = new Payout[](count);
        amounts = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            address account = _recipients[ids[i]][slots[i]].account;
            if (account == address(0) || msg.sender != account) revert NotRecipient();
            amounts[i] = _takeOwed(ids[i], slots[i], account, to);
            payouts[i] = Payout(pairOf[ids[i]], to, amounts[i]);
        }
        _pay(payouts);
    }

    /// @notice Pays each slot what it is owed, to its recipient. Anyone may, for a recipient with no code (a plain
    ///         wallet): a contract, the coin or an EIP-7702 account claims itself, so nothing is pushed into a contract.
    function push(PoolId[] calldata ids, uint256[] calldata slots)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        uint256 count = ids.length;
        if (count == 0 || count > MAX_BATCH || slots.length != count) revert InvalidBatch();
        Payout[] memory payouts = new Payout[](count);
        amounts = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            address account = _recipients[ids[i]][slots[i]].account;
            if (account == address(0) || account.code.length != 0) revert NotRecipient();
            amounts[i] = _takeOwed(ids[i], slots[i], account, account);
            payouts[i] = Payout(pairOf[ids[i]], account, amounts[i]);
        }
        _pay(payouts);
    }

    /// @notice Hands the caller's slot of a pool (what it is owed there, and on a lone-wallet pool the fee lever) to
    ///         `next`, with no accept step. Its share never changes. Never to the coin, the pair or another recipient.
    function setRecipient(PoolId id, uint256 slot, address next) external {
        Recipient storage r = _recipients[id][slot];
        address account = r.account;
        if (account == address(0) || msg.sender != account) revert NotRecipient();
        _checkPayee(next);
        if (next == pools[id].coin || Currency.unwrap(pairOf[id]) == next) revert InvalidRecipients();
        uint256 count = poolTerms[id].recipientCount;
        for (uint256 i; i < count; ++i) {
            if (_recipients[id][i].account == next) revert InvalidRecipients();
        }
        r.account = next;
        emit RecipientChanged(id, slot, account, next);
    }

    /// @notice A lone wallet recipient lowers its pool's fee, down to the tier's floor at most. The anti-snipe line ends
    ///         at the new fee. Never raised.
    function lowerFee(PoolId id, uint24 fee) external {
        Pool storage pool = _leverPool(id);
        (, uint24 floor,) = tierOf(pool.tier);
        if (fee < floor || fee >= pool.fee) revert InvalidFee();
        pool.fee = fee;
        emit FeeLowered(id, fee);
    }

    /// @notice A lone wallet recipient locks its pool's fee for good.
    function lockFee(PoolId id) external {
        Pool storage pool = _leverPool(id);
        pool.flags |= FEE_LOCKED;
        emit FeeLocked(id);
    }

    /// @notice Sends Kalos's part of each pool to protocolRecipient. Anyone may call it.
    function collectProtocol(PoolId[] calldata ids) external nonReentrant returns (uint256[] memory amounts) {
        uint256 count = ids.length;
        if (count == 0 || count > MAX_BATCH) revert InvalidBatch();
        address to = protocolRecipient;
        Payout[] memory payouts = new Payout[](count);
        amounts = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            PoolId id = ids[i];
            if (pools[id].coin == address(0)) revert UnknownPool(id);
            uint256 amount = totals[id].protocol - protocolPaid[id];
            if (amount != 0) {
                protocolPaid[id] += amount;
                emit ProtocolCollected(id, to, amount, msg.sender);
            }
            amounts[i] = amount;
            payouts[i] = Payout(pairOf[id], to, amount);
        }
        _pay(payouts);
    }

    /// @dev Only the PoolManager calls this, and only inside this hook's own unlock: payouts (claims burned, then
    ///      taken), the locked position's add (createPool), its fee collection (harvest).
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (uint8 action, bytes memory payload) = abi.decode(data, (uint8, bytes));
        if (action == ACTION_PAY) {
            Payout[] memory payouts = abi.decode(payload, (Payout[]));
            uint256 count = payouts.length;
            for (uint256 i; i < count; ++i) {
                Payout memory p = payouts[i];
                if (p.amount == 0) continue;
                // Burning the claims credits the hook; take pays that credit out: the hook's delta nets to zero.
                poolManager.burn(address(this), p.currency.toId(), p.amount);
                poolManager.take(p.currency, p.to, p.amount);
            }
            return "";
        }
        if (action == ACTION_SEED) return _seed(payload);
        return _harvest(payload);
    }

    // ------------------------------------------------------------------------------------------- views

    /// @inheritdoc IKalosLaunchHookHolders
    function holderSlotOf(address coin) external view returns (PoolId id, uint256 slot, Currency pair) {
        id = poolOfCoin[coin];
        uint8 holderSlot = poolTerms[id].holderSlot;
        if (PoolId.unwrap(id) == bytes32(0) || holderSlot == 0) revert NoHolderSlot(coin);
        return (id, holderSlot - 1, pairOf[id]);
    }

    /// @inheritdoc IKalosLaunchHookHolders
    function owed(PoolId id, uint256 slot) public view returns (uint256) {
        Recipient memory r = _recipients[id][slot];
        if (r.account == address(0)) return 0;
        return FullMath.mulDiv(totals[id].recipients, r.share, BPS) - recipientPaid[id][slot];
    }

    /// @notice A pool's recipient slot: its account (the coin for the holders' slot) and share in basis points.
    function recipientOf(PoolId id, uint256 slot) external view returns (address account, uint16 share) {
        Recipient memory r = _recipients[id][slot];
        return (r.account, r.share);
    }

    // (Quoting helpers, feeAt / antiSnipeFeeAt / hookFeeOf / protocolOwed, live in KalosLaunchHookLens: the hook's
    //  own bytes stay under the 24,576-byte limit with OpenZeppelin's anti-JIT code in.)

    // ------------------------------------------------------------------------------------------- anti-JIT (H-L1)

    /// @dev The anti-JIT clock is the timestamp, so ANTI_JIT_SECONDS means the same on all five chains. On Elysium and
    ///      Robinhood (Arbitrum Nitro) block.number is the PARENT chain's block (HyperEVM's, Ethereum's), and block times
    ///      differ across the rest (Base 2 s, BNB ~0.45-0.75 s, HyperEVM ~1 s). OpenZeppelin's own NOTE (v1.3.0-rc.0)
    ///      says to override this where block.number does not advance once per block. OpenZeppelin's names stay
    ///      ("block", "blockNumberOffset"): every such value of this hook is a timestamp or a number of seconds.
    function _getBlockNumber() internal view override returns (uint48) {
        return uint48(block.timestamp);
    }

    /// @dev OpenZeppelin v1.2.1's penalty with v1.3.0-rc.0's one change (tag v1.3.0-rc.0 30e72f9, squashed in b5f1057,
    ///      PR #222): rounded UP, so any non-zero fee inside the window bears at least one unit of penalty (v1.2.1
    ///      rounds down, so dust fees escaped it). v4-core's FullMath.mulDivRoundingUp gives the same value as rc.0's
    ///      Math.mulDiv(..., Math.Rounding.Ceil) without a second 512-bit mulDiv in the bytecode
    ///      (testFuzz_jit_ceilMatchesOpenZeppelin). The caller has checked now - lastAdded < blockNumberOffset.
    function _calculateLiquidityPenalty(BalanceDelta feeDelta, uint48 lastAddedLiquidityBlock)
        internal
        view
        override
        returns (BalanceDelta liquidityPenalty)
    {
        uint48 currentBlockNumber = _getBlockNumber();
        unchecked {
            uint256 left = blockNumberOffset - (currentBlockNumber - lastAddedLiquidityBlock); // won't overflow.
            uint256 amount0LiquidityPenalty =
                FullMath.mulDivRoundingUp(SafeCast.toUint128(feeDelta.amount0()), left, blockNumberOffset);
            uint256 amount1LiquidityPenalty =
                FullMath.mulDivRoundingUp(SafeCast.toUint128(feeDelta.amount1()), left, blockNumberOffset);
            // At most the fees themselves (left <= blockNumberOffset), so they fit int128 like the fees.
            liquidityPenalty = toBalanceDelta(amount0LiquidityPenalty.toInt128(), amount1LiquidityPenalty.toInt128());
        }
    }

    // ------------------------------------------------------------------------------------------- owner

    /// @notice Allows or stops a launch factory creating pools. Stopping one never touches its pools.
    function setLaunchFactory(address factory, bool allowed) external onlyOwner {
        if (
            factory == address(0)
                || (allowed && (factory == owner() || factory == address(this) || factory == address(poolManager)
                    || factory.code.length == 0))
        ) revert InvalidAddress();
        isLaunchFactory[factory] = allowed;
        emit LaunchFactorySet(factory, allowed);
    }

    /// @notice Kalos's part of every trade on pools created from now on, at most 0.4%; it may go back up to 0.4% after
    ///         being lowered. Live pools keep theirs (each only ever lowered, lowerProtocolFee).
    function setProtocolFee(uint24 fee) external onlyOwner {
        if (fee > PROTOCOL_FEE) revert InvalidFee();
        protocolFee = fee;
        emit ProtocolFeeSet(fee);
    }

    /// @notice Lowers Kalos's part on a live pool; what it gives up goes to the recipients from the next trade. Never
    ///         raised.
    function lowerProtocolFee(PoolId id, uint24 fee) external onlyOwner {
        Pool storage pool = pools[id];
        if (pool.coin == address(0)) revert UnknownPool(id);
        if (fee >= pool.protocolFee) revert InvalidFee();
        pool.protocolFee = fee;
        emit ProtocolFeeLowered(id, fee);
    }

    /// @notice Where Kalos's part goes (the chain's fee vault). It never touches the recipients' part.
    function setProtocolRecipient(address recipient) external onlyOwner {
        _setProtocolRecipient(recipient);
    }

    /// @notice Ownership is never given up (no one could stop a bad factory or move Kalos's vault).
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ------------------------------------------------------------------------------------------- internal

    /// @dev The terms' rules. They read only this hook's constants, its address and the calling factory (the same on
    ///      every chain), never a chain's own addresses (its pair token or PoolManager): a launch the home chain accepts
    ///      must open on every other chain of its table. A recipient that cannot claim (a token contract, say) only loses
    ///      its own share: the site offers wallets.
    function _checkTerms(LaunchTerms calldata terms) private view {
        // Audit W13-I1: the refusals in order: a tier past 4 is InvalidTier (tierOf), then an opening fee outside 1% and
        // 1.1%-10% is InvalidFee, then a tier that is not the fee's own is InvalidTier. With one tier per fee no opening
        // fee is below its tier's floor, so that case never reaches InvalidFee here; the site and API word both alike.
        (uint24 fee,,) = tierOf(terms.tier);
        uint24 open = terms.initialFee;
        // The opening fee: 1%, or any fee from 1.1% to 10% (no tier's floor takes the gap). For a lone wallet recipient it
        // is the same pool as launching at its tier's fee and lowering at once; no other pool can lower (audit W13-I9).
        if (open < 10_000 || open > 100_000 || (open > 10_000 && open < 11_000)) revert InvalidFee();
        // One tier per fee (12-04): the lowest level at or above it, so a fee always comes with the same floor and LP
        // fee (1.5% is tier 1, never tier 2). Any other tier is InvalidTier.
        if (open > fee) revert InvalidTier();
        if (terms.tier != 0) {
            (uint24 below,,) = tierOf(terms.tier - 1);
            if (open <= below) revert InvalidTier();
        }
        if (terms.antiSnipeFee == 0 && terms.antiSnipeSeconds == 0) {
            // off
        } else if (
            terms.antiSnipeFee <= fee || terms.antiSnipeFee > MAX_ANTI_SNIPE_FEE || terms.antiSnipeSeconds == 0
                || terms.antiSnipeSeconds > MAX_ANTI_SNIPE_SECONDS
        ) {
            revert InvalidAntiSnipe();
        }
        uint256 count = terms.recipients.length;
        if (count == 0 || count > MAX_RECIPIENTS || terms.shares.length != count) revert InvalidRecipients();
        uint256 sum;
        for (uint256 i; i < count; ++i) {
            address account = terms.recipients[i];
            // Never zero, this hook or the factory: none of them could ever claim.
            if (account == address(0) || account == address(this) || account == msg.sender || terms.shares[i] == 0) {
                revert InvalidRecipients();
            }
            for (uint256 j; j < i; ++j) {
                if (terms.recipients[j] == account) revert InvalidRecipients();
            }
            sum += terms.shares[i];
        }
        if (sum != BPS) revert InvalidRecipients();
    }

    /// @dev Uniswap's PoolManager on each launch chain (Elysium, Robinhood, BNB, Base, HyperEVM): never a recipient,
    ///      on any chain (C-L1, chain-independent).
    function _isLaunchPoolManager(address account) private pure returns (bool) {
        return account == 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1 || account == 0x8366a39CC670B4001A1121B8F6A443A643e40951
            || account == 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF || account == 0x498581fF718922c3f8e6A244956aF099B2652b2b
            || account == 0x12D4Fd9C5DeDd00ab8a0bCe2CF0167bbf94b6B1F;
    }

    /// @dev Whether `coin` is a holder-rewards coin bound to this hook: its hook() answers exactly this address (one
    ///      word). Read-only, with a fixed gas budget; a coin without hook() (the plain KalosLaunchCoin) answers no.
    function _isHolderCoin(address coin) private view returns (bool) {
        (bool ok, bytes memory ret) = coin.staticcall{gas: HOLDER_CHECK_GAS}(abi.encodeWithSignature("hook()"));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == uint256(uint160(address(this)));
    }

    /// @dev The pool a lever call acts on: a lone recipient's, not locked, called by that recipient.
    function _leverPool(PoolId id) private view returns (Pool storage pool) {
        pool = pools[id];
        if (pool.coin == address(0)) revert UnknownPool(id);
        if (msg.sender != _recipients[id][0].account || poolTerms[id].recipientCount != 1) revert NotRecipient();
        if (pool.flags & FEE_LOCKED != 0) revert FeeIsLocked();
    }

    /// @dev createPool's locked position: the coin's whole chain share as one single-sided position owned by this hook,
    ///      paid from the factory's allowance.
    function _seed(bytes memory payload) private returns (bytes memory) {
        (PoolKey memory key, bool coinIsZero, address from, int24 tickLower, int24 tickUpper, uint128 liquidity) =
            abi.decode(payload, (PoolKey, bool, address, int24, int24, uint128));
        (BalanceDelta delta,) = poolManager.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: int256(uint256(liquidity)),
                salt: bytes32(0)
            }),
            ""
        );
        int128 coinOwed = coinIsZero ? delta.amount0() : delta.amount1();
        int128 pairOwed = coinIsZero ? delta.amount1() : delta.amount0();
        if (pairOwed != 0 || coinOwed >= 0) revert NotSingleSided();
        Currency coin = coinIsZero ? key.currency0 : key.currency1;
        uint256 amount = uint256(uint128(-coinOwed));
        poolManager.sync(coin);
        SafeTransferLib.safeTransferFrom(ERC20(Currency.unwrap(coin)), from, address(poolManager), amount);
        if (poolManager.settle() != amount) revert NotSingleSided();
        return "";
    }

    /// @dev harvest's fee collection: a zero-liquidity modify of each pool's locked position returns its fees; the pair
    ///      side becomes this hook's claims, booked to the recipients; the coin side is taken here to be burned.
    function _harvest(bytes memory payload) private returns (bytes memory) {
        PoolId[] memory ids = abi.decode(payload, (PoolId[]));
        uint256 count = ids.length;
        uint256[] memory burned = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            PoolId id = ids[i];
            Pool memory pool = pools[id];
            if (pool.coin == address(0)) revert UnknownPool(id);
            PoolLine memory line = poolLines[id];
            bool coinIsZero = pool.flags & COIN_IS_ZERO != 0;
            Currency coin = Currency.wrap(pool.coin);
            Currency pair = pairOf[id];
            PoolKey memory key = PoolKey({
                currency0: coinIsZero ? coin : pair,
                currency1: coinIsZero ? pair : coin,
                fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
                tickSpacing: line.tickSpacing,
                hooks: IHooks(address(this))
            });
            (BalanceDelta delta,) = poolManager.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: line.seedLower,
                    tickUpper: line.seedUpper,
                    liquidityDelta: 0,
                    salt: bytes32(0)
                }),
                ""
            );
            uint256 pairFees = uint256(uint128(coinIsZero ? delta.amount1() : delta.amount0()));
            uint256 coinFees = uint256(uint128(coinIsZero ? delta.amount0() : delta.amount1()));
            if (pairFees != 0) {
                poolManager.mint(address(this), pair.toId(), pairFees);
                totals[id].recipients = (uint256(totals[id].recipients) + pairFees).toUint128();
            }
            if (coinFees != 0) poolManager.take(coin, address(this), coinFees);
            burned[i] = coinFees;
            emit SeedHarvested(id, pairFees, coinFees);
        }
        return abi.encode(burned);
    }

    /// @dev A payee must be able to receive: never zero, this hook, the PoolManager or the HOLDERS marker.
    function _checkPayee(address to) private view {
        if (to == address(0) || to == address(this) || to == address(poolManager) || to == HOLDERS) {
            revert InvalidAddress();
        }
    }

    /// @dev Books a slot's owed amount as paid and emits the claim.
    function _takeOwed(PoolId id, uint256 slot, address account, address to) private returns (uint256 amount) {
        amount = owed(id, slot);
        if (amount != 0) {
            recipientPaid[id][slot] += amount;
            emit Claimed(id, slot, account, to, amount, msg.sender);
        }
    }

    function _setProtocolRecipient(address recipient) private {
        if (recipient == address(0) || recipient == address(this) || recipient == address(poolManager)) {
            revert InvalidAddress();
        }
        protocolRecipient = recipient;
        emit ProtocolRecipientSet(recipient);
    }

    function _pay(Payout[] memory payouts) private {
        poolManager.unlock(abi.encode(ACTION_PAY, abi.encode(payouts)));
    }

    function _setSwap(uint24 h, bool buy) private {
        bytes32 slot = SWAP_SLOT;
        uint256 value = uint256(h) | (buy ? 1 << 24 : 0);
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }

    function _swap() private view returns (uint24 h, bool buy) {
        bytes32 slot = SWAP_SLOT;
        uint256 value;
        assembly ("memory-safe") {
            value := tload(slot)
        }
        h = uint24(value);
        buy = value >> 24 != 0;
    }

    function _setLaunchTx(PoolId id, address factory) private {
        bytes32 slot = keccak256(abi.encode(LAUNCH_TX_SLOT, id));
        assembly ("memory-safe") {
            tstore(slot, factory)
        }
    }

    function _launchTx(PoolId id) private view returns (address factory) {
        bytes32 slot = keccak256(abi.encode(LAUNCH_TX_SLOT, id));
        assembly ("memory-safe") {
            factory := tload(slot)
        }
    }

    function _abs(int128 x) private pure returns (uint256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return x < 0 ? uint256(-int256(x)) : uint256(int256(x));
    }

    /// @dev The fee on the specified amount (beforeSwap's): exact-in on the gross input, exact-out on the net output.
    function _specifiedFee(int256 amountSpecified, uint24 h) private pure returns (uint256) {
        // amountSpecified is an int128 widened by the PoolManager: its negation fits.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 amount = amountSpecified < 0 ? uint256(-amountSpecified) : uint256(amountSpecified);
        return _hookFeeOf(amountSpecified < 0, amount, h);
    }

    /// @dev The anti-snipe fee at `timestamp`: from `startFee` at the pool's start (end - window), down in a straight
    ///      line in whole seconds (the drop rounded down, so the fee rounds up) to `fee` at `end`. KalosLaunchHookLens
    ///      has the same formula for quoters (tested equal).
    function _antiSnipeFeeAt(uint24 startFee, uint16 window, uint24 fee, uint32 end, uint256 timestamp)
        private
        pure
        returns (uint24)
    {
        if (timestamp >= end) return fee;
        uint256 start = end - window;
        uint256 elapsed = timestamp > start ? timestamp - start : 0;
        return uint24(startFee - (uint256(startFee) - fee) * elapsed / window);
    }

    /// @dev The fee on an amount of the pair: h of a gross amount (exact-in: the input, or the pool's output), or the fee
    ///      that makes h of the gross when `amount` is what is left (exact-out: the output, or the pool's input). Rounds
    ///      up; zero only for a zero amount.
    function _hookFeeOf(bool exactIn, uint256 amount, uint24 h) private pure returns (uint256) {
        return exactIn ? FullMath.mulDivRoundingUp(amount, h, PIPS) : FullMath.mulDivRoundingUp(amount, h, PIPS - h);
    }
}
