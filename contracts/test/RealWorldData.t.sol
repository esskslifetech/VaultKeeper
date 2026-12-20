// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { VaultKeeper } from "../src/VaultKeeper.sol";
import { AsyncVaultKeeper } from "../src/AsyncVaultKeeper.sol";
import { PriceFeed } from "../src/PriceFeed.sol";
import { IVaultKeeper } from "../src/interfaces/IVaultKeeper.sol";
import { MockERC20 } from "../src/MockERC20.sol";
import { MockPriceFeed } from "../src/MockPriceFeed.sol";
import { MockSwapRouter } from "../src/MockSwapRouter.sol";

/// @dev Chainlink-shaped aggregator with 8-decimal equity quotes (the format the
///      real AAPL/USD and MSFT/USD feeds publish).
contract EquityAggregator {
    uint8 public decimals;
    int256 public answer;
    uint256 public updatedAt;
    uint80 public roundId;

    constructor(uint8 decimals_) {
        decimals = decimals_;
        updatedAt = block.timestamp;
        roundId = 1;
    }

    function set(int256 a) external {
        answer = a;
        updatedAt = block.timestamp;
        roundId += 1;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (roundId, answer, updatedAt, updatedAt, roundId);
    }
}

/// @notice Deep testing against realistic, recorded market data.
///
/// FIXTURE DATA — recorded public market levels (not live-fetched; the live-fork
/// suite stays skipped while its RPC host is off the network allowlist):
///   • AAPL/USD  259.65   (8-dec Chainlink scale: 25_965_000_000)
///   • MSFT/USD  498.30   (8-dec Chainlink scale: 49_830_000_000)
///   • TSLA/USD  415.60   SPY/USD 671.20 (repo strategy notes)
///   • USDC      6 decimals, $1.00
///   • Fee tiers documented in the repo's strategy notes: TSLAon 100 bps p.a.,
///     SPYon 30 bps p.a.
contract RealWorldDataTest is Test {
    // Recorded quote levels (8-dec chainlink scale).
    uint256 internal constant AAPL_USD_8 = 25_965_000_000; // $259.65
    uint256 internal constant MSFT_USD_8 = 49_830_000_000; // $498.30
    uint256 internal constant AAPL_USD_18 = 259.65e18;
    uint256 internal constant MSFT_USD_18 = 498.3e18;

    address internal keeper = address(0x1000);
    address internal userA = address(0xA1);
    address internal userB = address(0xB2);

    // ── full lifecycle through the REAL oracle pipeline ────────────────────

    function test_real_data_chainlink_pipeline_full_lifecycle() public {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 aapl = new MockERC20("Apple xStock", "AAPLx", 18);
        MockERC20 msft = new MockERC20("Microsoft xStock", "MSFTx", 18);

        // Real PriceFeed fed by Chainlink-shaped 8-dec aggregators.
        PriceFeed feed = new PriceFeed(address(this), address(this), address(this), 3_600, 8);
        EquityAggregator clAapl = new EquityAggregator(8);
        EquityAggregator clMsft = new EquityAggregator(8);
        clAapl.set(int256(AAPL_USD_8));
        clMsft.set(int256(MSFT_USD_8));

        feed.registerAsset(address(aapl));
        feed.registerAsset(address(msft));
        feed.addSource(address(aapl), address(clAapl), PriceFeed.SourceType.Chainlink, 10_000, bytes32(0));
        feed.addSource(address(msft), address(clMsft), PriceFeed.SourceType.Chainlink, 10_000, bytes32(0));
        feed.updatePrice(address(aapl));
        feed.updatePrice(address(msft));
        assertEq(feed.getPrice(address(aapl)), AAPL_USD_8, "raw 8-dec chainlink quote adopted");

        // Venue priced in lockstep with the oracle (router prices are 18-dec USD).
        MockSwapRouter router = new MockSwapRouter();
        router.setPair(address(usdc), address(aapl), 1e18, AAPL_USD_18);
        router.setPair(address(usdc), address(msft), 1e18, MSFT_USD_18);
        aapl.mint(address(router), 1_000_000e18);
        msft.mint(address(router), 1_000_000e18);
        usdc.mint(address(router), 100_000_000e6);

        address[] memory assets = new address[](2);
        assets[0] = address(aapl);
        assets[1] = address(msft);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 5_000;
        weights[1] = 5_000;

        VaultKeeper vault = new VaultKeeper(
            "VaultKeeper",
            "VKP",
            address(usdc),
            address(feed),
            address(router),
            IVaultKeeper.Strategy({ assets: assets, weights: weights }),
            address(this)
        );
        vault.setKeeper(keeper);
        vault.setManagementFee(500); // 5% p.a. — the repo's tested configuration

        usdc.mint(userA, 1_000_000e6);
        vm.startPrank(userA);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(10_000e6, userA); // $10,000 in
        vm.stopPrank();

        assertEq(vault.totalAssets(), 10_000e6, "first deposit lands at par");

        // Rebalance into the two equities at oracle prices.
        vm.prank(keeper);
        vault.rebalance();
        assertApproxEqRel(vault.totalAssets(), 10_000e6, 0.01e18, "rebalance at oracle prices is value-neutral");

        IVaultKeeper.StrategySnapshot[] memory sn = vault.strategyBreakdown();
        uint256 aaplValue = sn[0].valueInDepositAsset;
        uint256 msftValue = sn[1].valueInDepositAsset;
        uint256 nav = vault.totalAssets();
        assertApproxEqRel(aaplValue, nav / 2, 0.02e18, "leg one near 50%");
        assertApproxEqRel(msftValue, nav / 2, 0.02e18, "leg two near 50%");

        // A realistic +5% AAPL session, adopted through the real feed.
        clAapl.set(int256((AAPL_USD_8 * 105) / 100));
        feed.updatePrice(address(aapl));
        // Keep the venue in lockstep with the mark: the vault sizes swaps from the
        // oracle, the mock venue fills at pair prices, so both must agree.
        router.setPair(address(usdc), address(aapl), 1e18, (AAPL_USD_18 * 105) / 100);
        uint256 navAfterMove = vault.totalAssets();
        // Half the book rose 5% → NAV ≈ +2.5%.
        assertApproxEqRel(navAfterMove, 10_250e6, 0.02e18, "mark-to-market follows the chainlink move");

        // Ninety days pass: 5% p.a. management fee accrues (T × bps × elapsed).
        vm.warp(block.timestamp + 90 days);
        clAapl.set(int256((AAPL_USD_8 * 105) / 100)); // restamp heartbeats, keep the +5% mark
        clMsft.set(int256(MSFT_USD_8));
        feed.updatePrice(address(aapl));
        feed.updatePrice(address(msft));
        // Rebalance both refreshes the mark and persists the accrual (fees are
        // assessed lazily inside state-changing operations).
        vm.prank(keeper);
        vault.rebalance();

        uint256 accrued = vault.accruedFees();
        uint256 expected = (navAfterMove * 500 * 90 days) / (365 days * 10_000);
        assertApproxEqRel(accrued, expected, 0.02e18, "90d of 5% p.a. management fee");

        assertTrue(vault.feesSweepDue(), "sweep window elapsed");
        uint256 recipientBefore = usdc.balanceOf(address(this));
        uint256 collected = vault.sweepFees();
        assertEq(collected, accrued, "sweeper receives the whole accrual");
        assertEq(usdc.balanceOf(address(this)) - recipientBefore, collected, "cash actually arrived");
        assertEq(vault.accruedFees(), 0, "accrual cleared");

        // Exit: the preview bounds the burn (VK-L02) and cash covers it.
        uint256 shares = vault.balanceOf(userA);
        uint256 previewed = vault.previewRedeem(shares);
        vm.prank(userA);
        uint256 paid = vault.redeem(shares, userA, userA);
        assertLe(paid, previewed, "execution respects the preview");
        assertGt(paid, 9_000e6, "after a +2.5% mark and one quarter of fees, principal is intact");
    }

    // ── async request lifecycle through a realistic crash ──────────────────

    function test_real_data_async_request_through_crash_pays_in_full() public {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 aapl = new MockERC20("Apple xStock", "AAPLx", 18);
        MockERC20 msft = new MockERC20("Microsoft xStock", "MSFTx", 18);
        MockPriceFeed feed = new MockPriceFeed(18);
        feed.setPrice(address(aapl), AAPL_USD_18);
        feed.setPrice(address(msft), MSFT_USD_18);

        MockSwapRouter router = new MockSwapRouter();
        router.setPair(address(usdc), address(aapl), 1e18, AAPL_USD_18);
        router.setPair(address(usdc), address(msft), 1e18, MSFT_USD_18);
        aapl.mint(address(router), 1_000_000e18);
        msft.mint(address(router), 1_000_000e18);
        usdc.mint(address(router), 100_000_000e6);

        address[] memory assets = new address[](2);
        assets[0] = address(aapl);
        assets[1] = address(msft);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 6_000;
        weights[1] = 4_000;

        AsyncVaultKeeper vault = new AsyncVaultKeeper(
            "Async VaultKeeper",
            "aVKP",
            address(usdc),
            address(feed),
            address(router),
            IVaultKeeper.Strategy({ assets: assets, weights: weights }),
            address(this)
        );
        vault.setKeeper(keeper);

        usdc.mint(userA, 1_000_000e6);
        vm.startPrank(userA);
        usdc.approve(address(vault), type(uint256).max);
        vault.requestDeposit(25_000e6, userA, userA);
        vm.stopPrank();

        address[] memory list = new address[](1);
        list[0] = userA;
        vm.prank(keeper);
        vault.fulfillDeposits(list);
        vm.prank(userA);
        vault.deposit(25_000e6, userA);
        vm.prank(keeper);
        vault.rebalance();

        // Queue a redemption of ~40% of the position (share scale is offset-based,
        // so price the request from the actual balance), then watch a bad day hit.
        uint256 sharesToRequest = vault.balanceOf(userA) * 4 / 10;
        vm.prank(userA);
        vault.requestRedeem(sharesToRequest, userA, userA);
        vm.prank(keeper);
        vault.fulfillRedeems(list);

        uint256 owed = vault.claimableRedeemAssets(userA);
        assertGt(owed, 0, "payout fixed at request time");

        // −12% session across both names (a realistic risk-off day).
        feed.setPrice(address(aapl), (AAPL_USD_18 * 88) / 100);
        feed.setPrice(address(msft), (MSFT_USD_18 * 88) / 100);

        uint256 cash = usdc.balanceOf(address(vault));
        assertGe(cash, owed, "VK-H02: fixed payout fully cash-backed after the crash");

        uint256 balanceBefore = usdc.balanceOf(userA);
        vm.prank(userA);
        uint256 paid = vault.redeem(sharesToRequest, userA, userA);
        assertEq(paid, owed, "claim pays exactly the fixed amount");
        assertEq(usdc.balanceOf(userA) - balanceBefore, paid, "cash arrived");
        assertGe(
            usdc.balanceOf(address(vault)),
            vault.totalPendingDeposits() + vault.totalClaimableDeposits() + vault.totalPendingRedeemAssets()
                + vault.totalClaimableRedeemAssets(),
            "remaining buckets stay backed"
        );
    }

    // ── documented fee tiers produce exact accruals ────────────────────────

    function test_real_data_documented_fee_tier_accruals() public {
        _checkFeeTierAccrual(100); // TSLAon tier: 1% p.a. → $10,000 on $1M after a year
        _checkFeeTierAccrual(30); // SPYon tier: 0.3% p.a. → $3,000 on $1M after a year
    }

    function _checkFeeTierAccrual(uint256 feeBps) internal {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 aapl = new MockERC20("Apple xStock", "AAPLx", 18);
        MockERC20 msft = new MockERC20("Microsoft xStock", "MSFTx", 18);
        MockPriceFeed feed = new MockPriceFeed(18);
        feed.setPrice(address(aapl), 415.6e18); // TSLA recorded level
        feed.setPrice(address(msft), 671.2e18); // SPY recorded level

        MockSwapRouter router = new MockSwapRouter();
        router.setPair(address(usdc), address(aapl), 1e18, 415.6e18);
        router.setPair(address(usdc), address(msft), 1e18, 671.2e18);
        aapl.mint(address(router), 1_000_000e18);
        msft.mint(address(router), 1_000_000e18);
        usdc.mint(address(router), 100_000_000e6);

        address[] memory assets = new address[](2);
        assets[0] = address(aapl);
        assets[1] = address(msft);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 9_000;
        weights[1] = 1_000;

        VaultKeeper vault = new VaultKeeper(
            "VaultKeeper",
            "VKP",
            address(usdc),
            address(feed),
            address(router),
            IVaultKeeper.Strategy({ assets: assets, weights: weights }),
            address(this)
        );
        vault.setKeeper(keeper);
        vault.setManagementFee(feeBps);

        usdc.mint(userA, 2_000_000e6);
        vm.startPrank(userA);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1_000_000e6, userA); // $1,000,000 position
        vm.stopPrank();

        vm.warp(block.timestamp + 365 days);
        feed.setPrice(address(aapl), 415.6e18); // restamp after the warp
        feed.setPrice(address(msft), 671.2e18);
        // Persist the accrual by running an operation (fees assess lazily).
        vm.prank(keeper);
        vault.rebalance();

        uint256 accrued = vault.accruedFees();
        // One clean year on a flat NAV: T × bps / 10_000.
        uint256 expected = (1_000_000e6 * feeBps * 365 days) / (365 days * 10_000);
        assertApproxEqAbs(accrued, expected, 10, "documented tier accrues exactly T x bps x 1y");
    }

    // ── odd deposits, no dust theft ────────────────────────────────────────

    function test_real_data_odd_amounts_round_trip_exactly() public {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 aapl = new MockERC20("Apple xStock", "AAPLx", 18);
        MockERC20 msft = new MockERC20("Microsoft xStock", "MSFTx", 18);
        MockPriceFeed feed = new MockPriceFeed(18);
        feed.setPrice(address(aapl), AAPL_USD_18);
        feed.setPrice(address(msft), MSFT_USD_18);

        MockSwapRouter router = new MockSwapRouter();
        router.setPair(address(usdc), address(aapl), 1e18, AAPL_USD_18);
        router.setPair(address(usdc), address(msft), 1e18, MSFT_USD_18);
        aapl.mint(address(router), 1_000_000e18);
        msft.mint(address(router), 1_000_000e18);
        usdc.mint(address(router), 100_000_000e6);

        address[] memory assets = new address[](2);
        assets[0] = address(aapl);
        assets[1] = address(msft);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 5_000;
        weights[1] = 5_000;

        VaultKeeper vault = new VaultKeeper(
            "VaultKeeper",
            "VKP",
            address(usdc),
            address(feed),
            address(router),
            IVaultKeeper.Strategy({ assets: assets, weights: weights }),
            address(this)
        );
        vault.setKeeper(keeper);

        uint256 depositA = 12_345_678_901; // $12,345.678901 — maximum oddness
        uint256 depositB = 33_333_333_333; // $33,333.333333

        usdc.mint(userA, depositA);
        usdc.mint(userB, depositB);

        vm.startPrank(userA);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(depositA, userA);
        vm.stopPrank();

        vm.startPrank(userB);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(depositB, userB);
        vm.stopPrank();

        // Flat book (no fees, no price move): a full exit must return the exact
        // principal — no rounding may be siphoned off as dust.
        // NOTE: `prank` applies to the next call — a nested `balanceOf` staticcall
        // in the argument list would consume it, so read balances before pranking.
        uint256 sharesA = vault.balanceOf(userA);
        vm.prank(userA);
        uint256 paidA = vault.redeem(sharesA, userA, userA);
        assertEq(paidA, depositA, "first exit returns principal to the unit");

        uint256 sharesB = vault.balanceOf(userB);
        vm.prank(userB);
        uint256 paidB = vault.redeem(sharesB, userB, userB);
        assertEq(paidB, depositB, "second exit returns principal to the unit");

        assertEq(usdc.balanceOf(address(vault)), 0, "vault holds no stranded dust");
    }
}
