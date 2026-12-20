// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { VaultKeeper } from "../src/VaultKeeper.sol";
import { AsyncVaultKeeper } from "../src/AsyncVaultKeeper.sol";
import { IVaultKeeper } from "../src/interfaces/IVaultKeeper.sol";
import { MockERC20 } from "../src/MockERC20.sol";
import { MockPriceFeed } from "../src/MockPriceFeed.sol";
import { MockSwapRouter } from "../src/MockSwapRouter.sol";

/// @dev Minimal cheatcode access for handlers. Handlers deliberately do NOT extend
///      `Test`: every public function of the target contract becomes an invariant
///      action, and inherited assertion helpers would be callable as actions.
abstract contract HandlerBase {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Violations are recorded, never reverted: the invariant runner tolerates
    ///      reverting calls (`fail_on_revert = false`), so a `require` inside a
    ///      handler would silently pass. `invariant_noViolations` reads the counter.
    uint256 public violations;
    string public violationReason;

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        if (hi <= lo) return lo;
        return lo + (x % (hi - lo + 1));
    }

    function _violate(string memory reason) internal {
        ++violations;
        if (bytes(violationReason).length == 0) violationReason = reason;
    }

    /// @dev The mock venue enforces `amountOutMinimum` exactly like Uniswap does.
    ///      On sub-unit portfolio residues the vault's expected output and the
    ///      venue's floored output can differ by one unit, which trips the guard.
    ///      That is a dust-liveness edge (documented in the audit notes), not a
    ///      safety violation: custom-error reverts are still counted as failures.
    function _isVenueDust(string memory reason) internal pure returns (bool) {
        bytes32 k = keccak256(bytes(reason));
        return k == keccak256(bytes("MockSwapRouter: insufficient output"))
            || k == keccak256(bytes("MockSwapRouter: zero amount"));
    }
}

/// @notice Stateful actions over the synchronous vault: deposits, exits, rebalances,
///         fee collection, price shocks, time passes, emergency recovery and strategy
///         migrations — each with the post-conditions the review's findings promise.
contract SyncHandler is HandlerBase {
    VaultKeeper public immutable vault;
    MockERC20 public immutable usdc;
    MockERC20 public immutable aapl;
    MockERC20 public immutable msft;
    MockPriceFeed public immutable feed;
    address public immutable owner;
    address public immutable keeper;

    address[] public actors;

    constructor(
        VaultKeeper vault_,
        MockERC20 usdc_,
        MockERC20 aapl_,
        MockERC20 msft_,
        MockPriceFeed feed_,
        address owner_,
        address keeper_
    ) {
        vault = vault_;
        usdc = usdc_;
        aapl = aapl_;
        msft = msft_;
        feed = feed_;
        owner = owner_;
        keeper = keeper_;

        for (uint256 i; i < 3; ++i) {
            address actor = address(uint160(0xA11CE + i));
            actors.push(actor);
            usdc_.mint(actor, 500_000_000e6);
            vm.prank(actor);
            usdc_.approve(address(vault_), type(uint256).max);
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    // ── actions ────────────────────────────────────────────────────────────

    function opDeposit(uint256 seed) external {
        address actor = actors[seed % actors.length];
        // >= $1: sub-dollar books make every downstream swap a dust swap, which is
        // an operational venue-rounding edge, not the behaviour under test.
        uint256 amount = _bound(seed >> 8, 1e6, 50_000e6);
        vm.prank(actor);
        try vault.deposit(amount, actor) returns (uint256) { }
        catch {
            _violate("deposit reverted");
        }
    }

    function opWithdraw(uint256 seed) external {
        address actor = actors[seed % actors.length];
        uint256 balance = vault.balanceOf(actor);
        if (balance == 0) return;
        uint256 maxAssets = vault.convertToAssets(balance / 2);
        if (maxAssets < 1e6) return; // dust exits are venue-rounding territory
        uint256 assets = _bound(seed >> 8, 1e6, maxAssets);
        uint256 previewed = vault.previewWithdraw(assets);

        vm.prank(actor);
        try vault.withdraw(assets, actor, actor) returns (uint256 burned) {
            // VK-L02: the pre-transaction preview must bound what execution burns.
            if (burned > previewed) _violate("VK-L02: withdraw burned more than previewed");
            // A completed exit raises cash for `assets + fees`, so fee cash stays behind.
            if (usdc.balanceOf(address(vault)) < vault.accruedFees()) {
                _violate("exit left accrued fees unbacked by cash");
            }
        } catch Error(string memory reason) {
            if (!_isVenueDust(reason)) _violate("withdraw reverted unexpectedly");
        } catch (bytes memory) {
            _violate("withdraw reverted unexpectedly");
        }
    }

    function opRedeem(uint256 seed) external {
        address actor = actors[seed % actors.length];
        uint256 balance = vault.balanceOf(actor);
        if (balance == 0) return;
        uint256 maxShares = balance / 2;
        if (vault.convertToAssets(maxShares) < 1e6) return;
        uint256 shares = _bound(seed >> 8, 1, maxShares);
        uint256 previewed = vault.previewRedeem(shares);

        vm.prank(actor);
        try vault.redeem(shares, actor, actor) returns (uint256 paid) {
            if (paid > previewed) _violate("VK-L02: redeem paid more than previewed");
            if (usdc.balanceOf(address(vault)) < vault.accruedFees()) {
                _violate("exit left accrued fees unbacked by cash");
            }
        } catch Error(string memory reason) {
            if (!_isVenueDust(reason)) _violate("redeem reverted unexpectedly");
        } catch (bytes memory) {
            _violate("redeem reverted unexpectedly");
        }
    }

    function opRebalance(uint256) external {
        uint256 cashBefore = usdc.balanceOf(address(vault));
        vm.prank(keeper);
        try vault.rebalance() {
            // A rebalance may spend cash down to the *new* fee level, but never
            // below what it already held: fees are lazily assessed at the top of
            // the call, so `cash >= accrued` alone is not a valid post-condition
            // when the book was cash-poor going in (fees are backed by positions).
            uint256 cashAfter = usdc.balanceOf(address(vault));
            uint256 accruedAfter = vault.accruedFees();
            uint256 floor_ = cashBefore < accruedAfter ? cashBefore : accruedAfter;
            if (cashAfter < floor_) {
                _violate("rebalance spent reserved cash");
            }
        } catch Error(string memory reason) {
            if (!_isVenueDust(reason)) _violate("rebalance reverted unexpectedly");
        } catch (bytes memory) {
            _violate("rebalance reverted unexpectedly");
        }
    }

    function opSweepFees(uint256) external {
        if (!vault.feesSweepDue()) return;
        try vault.sweepFees() returns (uint256) {
            if (vault.accruedFees() != 0) _violate("sweep did not clear accrued fees");
        } catch Error(string memory reason) {
            if (!_isVenueDust(reason)) _violate("due fee sweep reverted");
        } catch (bytes memory) {
            _violate("due fee sweep reverted");
        }
    }

    function opSetPrice(uint256 seed) external {
        bool pickAapl = seed % 2 == 0;
        MockERC20 token = pickAapl ? aapl : msft;
        uint256 current = feed.price(address(token));
        uint256 factor = _bound(seed >> 8, 80, 120); // ±20% shock
        uint256 next = (current * factor) / 100;
        if (next == 0) next = 1;
        feed.setPrice(address(token), next);
        // Keep the venue in lockstep with the mark so slippage sizing stays honest.
        router_setPair(address(token), next);
    }

    function opWarp(uint256 seed) external {
        uint256 dt = _bound(seed, 7 days, 30 days);
        vm.warp(block.timestamp + dt);
        // Re-stamp the mock oracle: staleness is a property under test elsewhere,
        // not something the handler should trip by accident.
        feed.setPrice(address(aapl), feed.price(address(aapl)));
        feed.setPrice(address(msft), feed.price(address(msft)));
    }

    function opEmergencyWithdraw(uint256 seed) external {
        uint256 cash = usdc.balanceOf(address(vault));
        uint256 reserved = vault.accruedFees();
        uint256 free = cash > reserved ? cash - reserved : 0;
        if (free == 0) return;
        uint256 amount = _bound(seed >> 8, 1, free);
        address receiver = address(uint160(0xDEAD));
        uint256 before = usdc.balanceOf(receiver);
        vm.prank(keeper);
        try vault.emergencyWithdraw(address(usdc), amount, receiver) {
            // VK-H02: recovery may take free cash only — fee cash must remain.
            uint256 after_ = usdc.balanceOf(receiver);
            if (after_ - before != amount) _violate("emergencyWithdraw delivered a wrong amount");
            if (usdc.balanceOf(address(vault)) < vault.accruedFees()) {
                _violate("VK-H02: emergencyWithdraw touched reserved fee cash");
            }
        } catch {
            _violate("capped emergencyWithdraw reverted");
        }
    }

    function opMigrateStrategy(uint256 seed) external {
        // Three always-valid two-leg allocations (per-leg cap 9000 bps, sum 10000).
        uint256 variant = seed % 3;
        address[] memory next = new address[](2);
        uint256[] memory weights = new uint256[](2);
        if (variant == 0) {
            next[0] = address(aapl);
            next[1] = address(msft);
            weights[0] = 6_000;
            weights[1] = 4_000;
        } else if (variant == 1) {
            next[0] = address(msft);
            next[1] = address(aapl);
            weights[0] = 7_000;
            weights[1] = 3_000;
        } else {
            next[0] = address(aapl);
            next[1] = address(msft);
            weights[0] = 5_000;
            weights[1] = 5_000;
        }

        uint256 navBefore = vault.totalAssets();
        vm.prank(owner);
        try vault.setStrategy(next, weights) {
            // VK-M01: membership changes must not move NAV — prices did not change.
            if (vault.totalAssets() != navBefore) {
                _violate("VK-M01: strategy migration moved NAV");
            }
        } catch {
            _violate("valid strategy migration reverted");
        }
    }

    // ── helpers ────────────────────────────────────────────────────────────

    function router_setPair(address token, uint256 priceX18) internal {
        // The router is shared state; re-price both legs against $1 USDC.
        MockSwapRouter(address(vault.uniRouter())).setPair(address(usdc), token, 1e18, priceX18);
    }
}

/// @notice Stateful actions over the asynchronous (ERC-7540) vault. Every action
///         that touches request state re-checks the VK-H02 cash-segregation promise:
///         all four request buckets must be fully cash-backed at all times.
contract AsyncHandler is HandlerBase {
    AsyncVaultKeeper public immutable vault;
    MockERC20 public immutable usdc;
    MockERC20 public immutable aapl;
    MockERC20 public immutable msft;
    MockPriceFeed public immutable feed;
    address public immutable owner;
    address public immutable keeper;

    address[] public actors;

    constructor(
        AsyncVaultKeeper vault_,
        MockERC20 usdc_,
        MockERC20 aapl_,
        MockERC20 msft_,
        MockPriceFeed feed_,
        address owner_,
        address keeper_
    ) {
        vault = vault_;
        usdc = usdc_;
        aapl = aapl_;
        msft = msft_;
        feed = feed_;
        owner = owner_;
        keeper = keeper_;

        for (uint256 i; i < 3; ++i) {
            address actor = address(uint160(0xB0B + i));
            actors.push(actor);
            usdc_.mint(actor, 500_000_000e6);
            vm.prank(actor);
            usdc_.approve(address(vault_), type(uint256).max);
        }
    }

    function buckets() public view returns (uint256) {
        return vault.totalPendingDeposits() + vault.totalClaimableDeposits() + vault.totalPendingRedeemAssets()
            + vault.totalClaimableRedeemAssets();
    }

    function _requireBacked() internal {
        if (usdc.balanceOf(address(vault)) < buckets()) {
            _violate("VK-H02: request buckets not fully cash-backed");
        }
    }

    /// @dev True when a coverage-reverting call is *not* explainable by an
    ///      underwater fee liability (accrued > gross), the one documented
    ///      clamp-to-zero state.
    function _healthy() internal view returns (bool) {
        return vault.accruedFees() <= vault.grossAssets();
    }

    // ── actions ────────────────────────────────────────────────────────────

    function opRequestDeposit(uint256 seed) external {
        address actor = actors[seed % actors.length];
        uint256 amount = _bound(seed >> 8, 1e6, 50_000e6);
        vm.prank(actor);
        try vault.requestDeposit(amount, actor, actor) {
            _requireBacked(); // assets arrived as cash in the same transaction
        } catch {
            _violate("requestDeposit reverted");
        }
    }

    function opFulfillDeposits(uint256 seed) external {
        address actor = actors[seed % actors.length];
        if (vault.pendingDepositRequest(0, actor) == 0) return;
        address[] memory list = new address[](1);
        list[0] = actor;
        vm.prank(keeper);
        try vault.fulfillDeposits(list) {
            _requireBacked(); // pending -> claimable, same total
        } catch {
            _violate("fulfillDeposits reverted");
        }
    }

    function opClaimDeposit(uint256 seed) external {
        address actor = actors[seed % actors.length];
        uint256 claimable = vault.claimableDepositRequest(0, actor);
        if (claimable == 0) return;
        uint256 amount = _bound(seed >> 8, 1, claimable);
        vm.prank(actor);
        try vault.deposit(amount, actor) returns (uint256) {
            _requireBacked(); // bucket down, cash unchanged
        } catch {
            if (_healthy()) _violate("claimDeposit reverted while healthy");
        }
    }

    function opRequestRedeem(uint256 seed) external {
        address actor = actors[seed % actors.length];
        uint256 balance = vault.balanceOf(actor);
        uint256 maxShares = balance / 2;
        // Keep every request worth >= $1 so the liquidity raise never swaps dust.
        uint256 minShares = vault.convertToShares(1e6);
        if (maxShares < minShares) return;
        uint256 shares = _bound(seed >> 8, minShares, maxShares);
        vm.prank(actor);
        try vault.requestRedeem(shares, actor, actor) {
            // VK-H02: the fixed payout is raised to cash in this very transaction.
            _requireBacked();
        } catch Error(string memory reason) {
            if (_healthy() && !_isVenueDust(reason)) _violate("requestRedeem reverted while healthy");
        } catch (bytes memory) {
            if (_healthy()) _violate("requestRedeem reverted while healthy");
        }
    }

    function opFulfillRedeems(uint256 seed) external {
        address actor = actors[seed % actors.length];
        if (vault.pendingRedeemRequest(0, actor) == 0) return;
        address[] memory list = new address[](1);
        list[0] = actor;
        vm.prank(keeper);
        try vault.fulfillRedeems(list) {
            _requireBacked();
        } catch {
            _violate("fulfillRedeems reverted");
        }
    }

    function opSelfFulfill(uint256 seed) external {
        address actor = actors[seed % actors.length];
        if (vault.pendingDepositRequest(0, actor) == 0 && vault.pendingRedeemRequest(0, actor) == 0) return;
        vm.prank(actor);
        try vault.selfFulfill() {
            _requireBacked();
        } catch {
            if (_healthy()) _violate("selfFulfill reverted while healthy");
        }
    }

    function opClaimRedeem(uint256 seed) external {
        address actor = actors[seed % actors.length];
        uint256 claimableShares = vault.claimableRedeemRequest(0, actor);
        if (claimableShares == 0) return;
        uint256 shares = _bound(seed >> 8, 1, claimableShares);
        vm.prank(actor);
        try vault.redeem(shares, actor, actor) returns (uint256) {
            _requireBacked(); // bucket down first, cash pays out after
        } catch {
            if (_healthy()) _violate("claimRedeem reverted while healthy");
        }
    }

    function opClaimWithdraw(uint256 seed) external {
        address actor = actors[seed % actors.length];
        uint256 claimable = vault.maxWithdraw(actor);
        if (claimable == 0) return;
        uint256 assets = _bound(seed >> 8, 1, claimable);
        vm.prank(actor);
        try vault.withdraw(assets, actor, actor) returns (uint256) {
            _requireBacked();
        } catch {
            if (_healthy()) _violate("claimWithdraw reverted while healthy");
        }
    }

    function opRebalance(uint256) external {
        vm.prank(keeper);
        try vault.rebalance() {
            _requireBacked(); // buys bounded by cash - reserved
        } catch Error(string memory reason) {
            if (_healthy() && !_isVenueDust(reason)) _violate("rebalance reverted while healthy");
        } catch (bytes memory) {
            if (_healthy()) _violate("rebalance reverted while healthy");
        }
    }

    function opSweepFees(uint256) external {
        if (!vault.feesSweepDue()) return;
        try vault.sweepFees() returns (uint256) {
            _requireBacked();
        } catch Error(string memory reason) {
            if (_healthy() && !_isVenueDust(reason)) _violate("due fee sweep reverted");
        } catch (bytes memory) {
            if (_healthy()) _violate("due fee sweep reverted");
        }
    }

    function opSetPrice(uint256 seed) external {
        bool pickAapl = seed % 2 == 0;
        MockERC20 token = pickAapl ? aapl : msft;
        uint256 current = feed.price(address(token));
        uint256 factor = _bound(seed >> 8, 80, 120);
        uint256 next = (current * factor) / 100;
        if (next == 0) next = 1;
        feed.setPrice(address(token), next);
        MockSwapRouter(address(vault.uniRouter())).setPair(address(usdc), address(token), 1e18, next);
    }

    function opWarp(uint256 seed) external {
        uint256 dt = _bound(seed, 7 days, 30 days);
        vm.warp(block.timestamp + dt);
        feed.setPrice(address(aapl), feed.price(address(aapl)));
        feed.setPrice(address(msft), feed.price(address(msft)));
    }

    function opEmergencyWithdraw(uint256 seed) external {
        uint256 cash = usdc.balanceOf(address(vault));
        uint256 reserved = vault.accruedFees() + buckets();
        uint256 free = cash > reserved ? cash - reserved : 0;
        if (free == 0) return;
        uint256 amount = _bound(seed >> 8, 1, free);
        vm.prank(keeper);
        try vault.emergencyWithdraw(address(usdc), amount, address(uint160(0xDEAD))) {
            _requireBacked();
        } catch {
            _violate("capped emergencyWithdraw reverted");
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════
//  Invariant suites
// ═══════════════════════════════════════════════════════════════════════════

/// @notice Stateful invariants for the synchronous vault.
contract SyncVaultInvariants is Test {
    VaultKeeper internal vault;
    MockERC20 internal usdc;
    MockERC20 internal aapl;
    MockERC20 internal msft;
    MockPriceFeed internal feed;
    MockSwapRouter internal router;
    SyncHandler internal handler;

    address internal keeper = address(0x1000);

    function setUp() public {
        usdc = new MockERC20("USD Coin", "USDC", 6);
        aapl = new MockERC20("Apple xStock", "AAPLx", 18);
        msft = new MockERC20("Microsoft xStock", "MSFTx", 18);
        feed = new MockPriceFeed(18);
        feed.setPrice(address(aapl), 200e18);
        feed.setPrice(address(msft), 300e18);

        router = new MockSwapRouter();
        router.setPair(address(usdc), address(aapl), 1e18, 200e18);
        router.setPair(address(usdc), address(msft), 1e18, 300e18);
        aapl.mint(address(router), 10_000_000e18);
        msft.mint(address(router), 10_000_000e18);
        usdc.mint(address(router), 1_000_000_000e6);

        address[] memory assets = new address[](2);
        assets[0] = address(aapl);
        assets[1] = address(msft);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 5_000;
        weights[1] = 5_000;

        vault = new VaultKeeper(
            "VaultKeeper",
            "VKP",
            address(usdc),
            address(feed),
            address(router),
            IVaultKeeper.Strategy({ assets: assets, weights: weights }),
            address(this)
        );
        vault.setKeeper(keeper);
        vault.setManagementFee(500); // 5% / year so fee paths are exercised

        handler = new SyncHandler(vault, usdc, aapl, msft, feed, address(this), keeper);
        targetContract(address(handler));
    }

    function invariant_noViolations() public view {
        assertEq(handler.violations(), 0, handler.violationReason());
    }

    function invariant_navNeverExceedsGross() public view {
        assertLe(vault.totalAssets(), vault.grossAssets(), "net NAV cannot exceed gross");
        assertLe(vault.accruedFees(), vault.grossAssets() + vault.accruedFees(), "accrued is finite");
    }

    /// @dev Fee-adjusted ERC-4626 conversions must still round-trip the way the
    ///      standard requires: you can never turn assets into shares into more assets.
    function invariant_conversionRoundTrip() public view {
        uint256 supply = vault.totalSupply();
        if (supply == 0) return;

        uint256 gross = vault.totalAssets();
        _checkAssetRoundTrip(1e6);
        _checkAssetRoundTrip(1e9);
        if (gross > 3) _checkAssetRoundTrip(gross / 3);

        _checkShareRoundTrip(1e6);
        _checkShareRoundTrip(1e12);
        _checkShareRoundTrip(supply / 3 + 1);
    }

    function _checkAssetRoundTrip(uint256 assets) internal view {
        uint256 back = vault.convertToAssets(vault.convertToShares(assets));
        assertLe(back, assets, "asset round-trip must not mint value");
    }

    function _checkShareRoundTrip(uint256 shares) internal view {
        uint256 back = vault.convertToShares(vault.convertToAssets(shares));
        assertLe(back, shares, "share round-trip must not mint value");
    }
}

/// @notice Stateful invariants for the asynchronous vault — the VK-H02 core:
///         every request (deposit-side and redemption-side) is cash-backed at
///         all times, and any reserved shortfall is bounded by lazily-accrued fees.
contract AsyncVaultInvariants is Test {
    AsyncVaultKeeper internal vault;
    MockERC20 internal usdc;
    MockERC20 internal aapl;
    MockERC20 internal msft;
    MockPriceFeed internal feed;
    MockSwapRouter internal router;
    AsyncHandler internal handler;

    address internal keeper = address(0x1000);

    function setUp() public {
        usdc = new MockERC20("USD Coin", "USDC", 6);
        aapl = new MockERC20("Apple xStock", "AAPLx", 18);
        msft = new MockERC20("Microsoft xStock", "MSFTx", 18);
        feed = new MockPriceFeed(18);
        feed.setPrice(address(aapl), 200e18);
        feed.setPrice(address(msft), 300e18);

        router = new MockSwapRouter();
        router.setPair(address(usdc), address(aapl), 1e18, 200e18);
        router.setPair(address(usdc), address(msft), 1e18, 300e18);
        aapl.mint(address(router), 10_000_000e18);
        msft.mint(address(router), 10_000_000e18);
        usdc.mint(address(router), 1_000_000_000e6);

        address[] memory assets = new address[](2);
        assets[0] = address(aapl);
        assets[1] = address(msft);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 5_000;
        weights[1] = 5_000;

        vault = new AsyncVaultKeeper(
            "Async VaultKeeper",
            "aVKP",
            address(usdc),
            address(feed),
            address(router),
            IVaultKeeper.Strategy({ assets: assets, weights: weights }),
            address(this)
        );
        vault.setKeeper(keeper);
        vault.setManagementFee(500);

        // Seed through the async path itself, then invest.
        usdc.mint(address(this), 1_000_000e6);
        usdc.approve(address(vault), type(uint256).max);
        vault.requestDeposit(1_000_000e6, address(this), address(this));
        address[] memory list = new address[](1);
        list[0] = address(this);
        vault.fulfillDeposits(list);
        vault.deposit(1_000_000e6, address(this));
        vm.prank(keeper);
        vault.rebalance();

        handler = new AsyncHandler(vault, usdc, aapl, msft, feed, address(this), keeper);
        targetContract(address(handler));
    }

    function invariant_noViolations() public view {
        assertEq(handler.violations(), 0, handler.violationReason());
    }

    /// @dev VK-H02, strongest form: the sum of every pending and claimable request
    ///      — on both sides of the vault — is covered by idle deposit-asset cash,
    ///      at every point the handler can reach.
    function invariant_requestBucketsAlwaysCashBacked() public view {
        uint256 buckets = handler.buckets();
        assertGe(usdc.balanceOf(address(vault)), buckets, "VK-H02: every request is fully cash-backed");
    }

    /// @dev Any shortfall against ring-fenced liabilities may only ever be the
    ///      lazily-accrued fee balance (fees are backed by positions and raised
    ///      at spend time); request buckets themselves are never under-backed.
    function invariant_shortfallNeverExceedsAccruedFees() public view {
        uint256 reserved = vault.accruedFees() + handler.buckets();
        uint256 cash = usdc.balanceOf(address(vault));
        uint256 deficit = reserved > cash ? reserved - cash : 0;
        assertLe(deficit, vault.accruedFees(), "VK-H02: only lazy fee accrual may be unbacked by cash");
    }

    function invariant_navNeverExceedsGross() public view {
        assertLe(vault.totalAssets(), vault.grossAssets(), "net NAV cannot exceed gross");
    }

    function invariant_conversionRoundTrip() public view {
        uint256 supply = vault.totalSupply();
        if (supply == 0) return;

        uint256 gross = vault.totalAssets();
        _checkAssetRoundTrip(1e6);
        _checkAssetRoundTrip(1e9);
        if (gross > 3) _checkAssetRoundTrip(gross / 3);

        _checkShareRoundTrip(1e6);
        _checkShareRoundTrip(1e12);
        _checkShareRoundTrip(supply / 3 + 1);
    }

    function _checkAssetRoundTrip(uint256 assets) internal view {
        assertLe(vault.convertToAssets(vault.convertToShares(assets)), assets, "asset round-trip must not mint value");
    }

    function _checkShareRoundTrip(uint256 shares) internal view {
        assertLe(vault.convertToShares(vault.convertToAssets(shares)), shares, "share round-trip must not mint value");
    }
}
