// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test, Vm, console2 } from "forge-std/Test.sol";
import { Bytes } from "@openzeppelin/contracts/utils/Bytes.sol";
import { VaultKeeper } from "../src/VaultKeeper.sol";
import { IVaultKeeper } from "../src/interfaces/IVaultKeeper.sol";
import {
    Automation,
    AutomationPaused,
    ConsecutiveFailuresExceeded,
    InvalidInterval,
    KeeperNotAllowed,
    NoWorkSelected,
    UnknownTriggerBits,
    Unauthorized,
    UnsupportedDataVersion,
    ZeroEmergencyTarget
} from "../src/Automation.sol";
import { EmergencyWithdrawFailed } from "../src/Automation.sol";
import { MockERC20 } from "../src/MockERC20.sol";
import { MockPriceFeed } from "../src/MockPriceFeed.sol";
import { MockSwapRouter } from "../src/MockSwapRouter.sol";

/// @title AutomationTest
/// @notice Regression suite for the Chainlink Automation keeper.
contract AutomationTest is Test {
    VaultKeeper internal vault;
    Automation internal automation;
    MockERC20 internal usdc;
    MockERC20 internal aapl;
    MockERC20 internal msft;
    MockPriceFeed internal feed;
    MockSwapRouter internal router;

    address internal user = address(0xA11CE);
    uint256 internal constant INTERVAL = 3_600;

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
        aapl.mint(address(router), 1_000_000e18);
        msft.mint(address(router), 1_000_000e18);
        usdc.mint(address(router), 100_000_000e6);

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

        automation = new Automation(address(vault), address(0), address(this), INTERVAL);

        usdc.mint(user, 1_000_000e6);
        vm.prank(user);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(user);
        vault.deposit(1_000_000e6, user); // capital for the keeper to allocate
    }

    // ═══════════════════════════════════════════════════════════════════════

    /// Regression: the deploy scripts never called `vault.setKeeper(automation)`, so
    /// every upkeep failed and the breaker locked the keeper out permanently.
    /// `checkUpkeep` now reports the misconfiguration instead of requesting doomed work.
    function test_H1_checkUpkeep_refuses_when_not_authorized() public {
        assertFalse(automation.vaultKeeperAuthorized(), "not authorized yet");
        (bool needed,) = automation.checkUpkeep("");
        assertFalse(needed, "must not request upkeep it cannot perform");
        assertFalse(automation.isVaultHealthy());

        // Authorise it, exactly as script/Deploy.s.sol now does.
        vault.setKeeper(address(automation));
        assertTrue(automation.vaultKeeperAuthorized());
        assertTrue(automation.isVaultHealthy());

        (needed,) = automation.checkUpkeep("");
        assertTrue(needed, "now the keeper has work to do");
    }

    /// Regression: one upkeep used to execute `rebalance()` twice, because timestamp
    /// and deviation triggers shared bit 0.
    function test_H3_one_upkeep_rebalances_exactly_once() public {
        vault.setKeeper(address(automation));
        vm.warp(block.timestamp + INTERVAL + 1);

        (bool needed, bytes memory performData) = automation.checkUpkeep("");
        assertTrue(needed);

        (, uint256 bitmask,) = abi.decode(performData, (uint8, uint256, uint256));
        console2.log("trigger bitmask:", bitmask);
        assertTrue(bitmask & automation.TRIGGER_TIME_REBALANCE() != 0, "time bit");
        assertTrue(bitmask & automation.TRIGGER_PRICE_DEVIATION() != 0, "deviation bit");

        automation.performUpkeep(performData);

        assertEq(vault.rebalanceCount(), 1, "exactly one rebalance");
        assertEq(automation.totalRebalances(), 1, "counted once");
        assertEq(automation.consecutiveFailures(), 0, "succeeded");
    }

    function test_trigger_bits_are_distinct() public view {
        assertTrue(automation.TRIGGER_TIME_REBALANCE() != automation.TRIGGER_PRICE_DEVIATION());
        assertTrue(automation.TRIGGER_TIME_REBALANCE() != automation.TRIGGER_LIQUIDATION());
        assertTrue(automation.TRIGGER_PRICE_DEVIATION() != automation.TRIGGER_LIQUIDATION());
    }

    /// Regression: the breaker used to revert forever with no reset path.
    function test_H1_circuit_breaker_trips_and_can_be_reset() public {
        vault.setKeeper(address(automation));
        vm.warp(block.timestamp + INTERVAL + 1);
        (, bytes memory performData) = automation.checkUpkeep("");

        // Make the underlying rebalance fail.
        vault.setKeeper(address(0xDEAD));

        for (uint256 i; i < 3; ++i) {
            automation.performUpkeep(performData);
        }

        assertEq(automation.consecutiveFailures(), 3);
        assertTrue(automation.circuitBreakerTripped());

        // Automation now stops asking for work...
        (bool needed,) = automation.checkUpkeep("");
        assertFalse(needed, "no work requested while tripped");

        // ...and further upkeeps revert rather than silently burning gas.
        vm.expectRevert(abi.encodeWithSelector(ConsecutiveFailuresExceeded.selector, 3, 3));
        automation.performUpkeep(performData);

        // Governor clears it and the keeper works again.
        automation.resetCircuitBreaker();
        assertEq(automation.consecutiveFailures(), 0);
        assertFalse(automation.circuitBreakerTripped());

        vault.setKeeper(address(automation));
        automation.performUpkeep(performData);
        assertEq(automation.totalRebalances(), 1, "recovered");
    }

    /// Regression: custom errors were hex-dumped; `Error(string)` reverts are now decoded.
    function test_error_reason_is_decoded() public {
        vault.setKeeper(address(automation));
        vm.warp(block.timestamp + INTERVAL + 1);
        (, bytes memory performData) = automation.checkUpkeep("");

        // Make the swap fail with a string revert.
        uint256 parRate = router.rateX18(keccak256(abi.encodePacked(address(usdc), address(aapl))));
        router.setRate(address(usdc), address(aapl), parRate / 1_000);

        vm.recordLogs();
        automation.performUpkeep(performData);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 topic = keccak256("ErrorRecorded(uint256,string)");
        string memory rebalanceError;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != topic) continue;
            (, string memory message) = abi.decode(logs[i].data, (uint256, string));
            if (bytes(message).length > 0 && rebalanceErrorEqual(message)) rebalanceError = message;
        }

        assertTrue(rebalanceErrorEqual(rebalanceError), "router reason decoded, not hex dumped");
        assertFalse(startsWithHex(rebalanceError), "no hex blob");

        // The top-level note is recorded as readable text too, not as raw bytes.
        assertEq(automation.lastError(), "PERFORM_UPKEEP: No action succeeded");
        assertEq(automation.consecutiveFailures(), 1);
    }

    function rebalanceErrorEqual(string memory got) internal pure returns (bool) {
        return keccak256(bytes(got)) == keccak256(bytes("REBALANCE: MockSwapRouter: insufficient output"));
    }

    function startsWithHex(string memory s) internal pure returns (bool) {
        bytes memory b = bytes(s);
        return b.length >= 2 && b[0] == "0" && b[1] == "x";
    }

    function test_pause_blocks_upkeep() public {
        vault.setKeeper(address(automation));
        automation.setPaused(true, "maintenance");

        (bool needed,) = automation.checkUpkeep("");
        assertFalse(needed, "paused");

        bytes memory performData = abi.encode(automation.DATA_VERSION(), uint256(1), uint256(0));
        vm.expectRevert(AutomationPaused.selector);
        automation.performUpkeep(performData);

        automation.setPaused(false, "");
        (needed,) = automation.checkUpkeep("");
        assertTrue(needed);
    }

    function test_unsupported_data_version_reverts() public {
        vault.setKeeper(address(automation));
        bytes memory bad = abi.encode(uint8(99), uint256(1), uint256(0));
        vm.expectRevert(abi.encodeWithSelector(UnsupportedDataVersion.selector, 99));
        automation.performUpkeep(bad);
    }

    function test_keeper_whitelist() public {
        vault.setKeeper(address(automation));
        automation.setUseKeeperWhitelist(true);
        automation.setKeeperWhitelist(address(0xBEEF), true);

        bytes memory performData = abi.encode(automation.DATA_VERSION(), uint256(1), uint256(0));

        vm.expectRevert(abi.encodeWithSelector(KeeperNotAllowed.selector, address(this)));
        automation.performUpkeep(performData);

        vm.prank(address(0xBEEF));
        automation.performUpkeep(performData);
        assertEq(automation.totalRebalances(), 1);
    }

    function test_governance_only() public {
        vm.prank(address(0xDEAD));
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, address(0xDEAD), "GOVERNOR"));
        automation.setRebalanceInterval(7_200);

        vm.prank(address(0xDEAD));
        vm.expectRevert();
        automation.resetCircuitBreaker();

        automation.setRebalanceInterval(7_200);
        assertEq(automation.rebalanceInterval(), 7_200);

        vm.expectRevert(abi.encodeWithSelector(InvalidInterval.selector, uint256(10), uint256(300), uint256(2_592_000)));
        automation.setRebalanceInterval(10);
    }

    function test_liquidation_is_off_until_collateral_is_configured() public {
        // xStocks is unset in this deployment, so liquidation can never trigger.
        assertEq(address(automation.xStocks()), address(0));

        automation.setCollateralConfig(address(usdc), address(feed));
        assertEq(automation.collateralAsset(), address(usdc));

        (bool needed, bytes memory performData) = automation.checkUpkeep("");
        if (needed) {
            (, uint256 bitmask,) = abi.decode(performData, (uint8, uint256, uint256));
            assertEq(bitmask & automation.TRIGGER_LIQUIDATION(), 0, "no liquidation without a protocol");
        }

        automation.setLiquidationEnabled(false);
        assertFalse(automation.liquidationEnabled());
    }

    /// Regression: the vault's `emergencyWithdraw` was owner-only while `Automation`
    /// called it as a contract, so this recovery path could never have worked.
    function test_emergency_withdraw_requires_target() public {
        vm.expectRevert(ZeroEmergencyTarget.selector);
        automation.emergencyWithdraw(address(usdc), 1e6);

        automation.setEmergencyTarget(address(0xBEEF));
        vault.setKeeper(address(automation));
        usdc.mint(address(vault), 5e6);

        automation.emergencyWithdraw(address(usdc), 5e6);
        assertEq(usdc.balanceOf(address(0xBEEF)), 5e6);
    }

    /// Without the keeper role the vault rejects the call, and the failure is surfaced
    /// as a readable string rather than a silent no-op.
    function test_emergency_withdraw_reports_vault_rejection() public {
        automation.setEmergencyTarget(address(0xBEEF));
        usdc.mint(address(vault), 5e6);

        try automation.emergencyWithdraw(address(usdc), 5e6) {
            fail("expected the vault to reject the call");
        } catch (bytes memory data) {
            assertEq(bytes4(data), EmergencyWithdrawFailed.selector, "typed error");
            string memory reason = abi.decode(Bytes.slice(data, 4), (string));
            console2.log("surfaced reason:", reason);
            assertGt(bytes(reason).length, 0, "reason captured");
            assertTrue(keccak256(bytes(reason)) != keccak256(bytes("UNKNOWN")), "not an opaque placeholder");
        }
    }

    function test_snapshot_reports_configuration() public {
        Automation.AutomationSnapshot memory snap = automation.getSnapshot();
        assertEq(snap.vaultAddress, address(vault));
        assertEq(snap.governor, address(this));
        assertEq(snap.rebalanceInterval, INTERVAL);
        assertEq(snap.priceDeviationBps, 500);
        assertFalse(snap.vaultKeeperAuthorized, "not yet authorized");

        vault.setKeeper(address(automation));
        snap = automation.getSnapshot();
        assertTrue(snap.vaultKeeperAuthorized);
        assertTrue(snap.vaultKeeperAuthorized);
    }

    function test_timeUntilNextRebalance() public {
        uint256 t0 = vm.getBlockTimestamp();
        assertEq(automation.timeUntilNextRebalance(), INTERVAL - 0);

        vm.warp(t0 + INTERVAL / 2);
        assertEq(automation.timeUntilNextRebalance(), INTERVAL / 2);

        vm.warp(t0 + INTERVAL + INTERVAL / 2);
        assertEq(automation.timeUntilNextRebalance(), 0);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  Review regressions — VK-L01 (upkeep payload validation)
    // ═══════════════════════════════════════════════════════════════════════

    /// VK-L01: a payload with unknown trigger bits is rejected outright, and the
    /// rejection must not advance the failure breaker — caller-selected work is
    /// not a failed execution attempt.
    function test_review_l01_unknown_trigger_bits_revert_without_tripping_breaker() public {
        vault.setKeeper(address(automation));

        bytes memory bad = abi.encode(automation.DATA_VERSION(), uint256(1 << 9), uint256(0));
        vm.expectRevert(abi.encodeWithSelector(UnknownTriggerBits.selector, uint256(1 << 9)));
        automation.performUpkeep(bad);

        assertEq(automation.consecutiveFailures(), 0, "rejection does not count as failure");
        assertFalse(automation.circuitBreakerTripped());
    }

    /// VK-L01: an empty selection is likewise rejected without touching the breaker.
    function test_review_l01_empty_work_does_not_advance_the_breaker() public {
        vault.setKeeper(address(automation));

        bytes memory empty = abi.encode(automation.DATA_VERSION(), uint256(0), uint256(0));
        vm.expectRevert(NoWorkSelected.selector);
        automation.performUpkeep(empty);

        assertEq(automation.consecutiveFailures(), 0, "empty payload never trips the breaker");
    }

    /// VK-L01: a submission whose bits are no longer due records the miss for
    /// observability but does not walk the vault toward an irreversible lockout.
    function test_review_l01_stale_only_submission_records_miss_without_counter() public {
        vault.setKeeper(address(automation));
        vm.warp(block.timestamp + INTERVAL + 1);

        (bool needed, bytes memory performData) = automation.checkUpkeep("");
        assertTrue(needed);
        automation.performUpkeep(performData);
        assertEq(automation.totalRebalances(), 1, "the honest attempt ran");

        // Back within the interval and with weights on target: the TIME bit alone
        // is a stale request.
        bytes memory stale = abi.encode(automation.DATA_VERSION(), automation.TRIGGER_TIME_REBALANCE(), uint256(0));
        automation.performUpkeep(stale);

        assertEq(automation.consecutiveFailures(), 0, "not-due work does not count as a failure");
        assertEq(automation.lastError(), "PERFORM_UPKEEP: No due work in request", "miss stays observable");
        assertEq(automation.totalRebalances(), 1, "no spurious rebalance");
    }

    /// VK-L01: a genuinely attempted failure counts, and a later success resets —
    /// the breaker tracks execution attempts, never payload contents.
    function test_review_l01_success_resets_breaker_after_prior_failure() public {
        vault.setKeeper(address(automation));
        vm.warp(block.timestamp + INTERVAL + 1);
        (, bytes memory performData) = automation.checkUpkeep("");

        vault.setKeeper(address(0xDEAD)); // the vault will reject the rebalance
        automation.performUpkeep(performData);
        assertEq(automation.consecutiveFailures(), 1, "attempted failure counts");

        vault.setKeeper(address(automation)); // still due: the failed run advanced nothing
        automation.performUpkeep(performData);
        assertEq(automation.consecutiveFailures(), 0, "success resets the breaker");
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  Review regressions — VK-L04 / VK-L05 (liquidation execution)
    // ═══════════════════════════════════════════════════════════════════════

    /// Deploys an Automation wired to a controllable xStocks mock and a usable
    /// collateral quote, with the vault authorising it as keeper.
    function _liquidationAutomation() internal returns (Automation bot, MockXStocks x) {
        vm.warp(block.timestamp + 10_000); // keep all age arithmetic away from genesis
        x = new MockXStocks();
        bot = new Automation(address(vault), address(x), address(this), INTERVAL);
        vault.setKeeper(address(bot));
        bot.setCollateralConfig(address(usdc), address(feed));
        feed.setPrice(address(usdc), 1e18); // $1 collateral quote, fresh
    }

    /// VK-L04: `liquidationEnabled` gates execution, not just the view — a keeper
    /// payload must not be able to liquidate while the governor has the gate off.
    function test_review_l04_liquidation_gate_is_enforced_at_execution() public {
        (Automation bot, MockXStocks x) = _liquidationAutomation();
        x.addStock("AAPLx", 200e8);
        x.setBalance(address(vault), "AAPLx", 100e18);
        x.setLiquidatable("AAPLx", true);

        bytes memory data = abi.encode(bot.DATA_VERSION(), bot.TRIGGER_LIQUIDATION(), uint256(1));

        bot.setLiquidationEnabled(false);
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 0, "gate honoured at execution, not only in checkUpkeep");
        assertEq(bot.consecutiveFailures(), 0, "refusal is not a failure");

        bot.setLiquidationEnabled(true);
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 1, "executes when the gate allows");
    }

    /// VK-L04: a zero, stale or future-dated price quote must cause a skip — never
    /// a liquidation with a zero (unconstrained) minimum-out floor.
    function test_review_l04_unusable_quote_skips_instead_of_floorless_liquidation() public {
        (Automation bot, MockXStocks x) = _liquidationAutomation();
        x.addStock("AAPLx", 200e8);
        x.setBalance(address(vault), "AAPLx", 100e18);
        x.setLiquidatable("AAPLx", true);

        bytes memory data = abi.encode(bot.DATA_VERSION(), bot.TRIGGER_LIQUIDATION(), uint256(1));

        // Zero stock quote: skipped, and the failed attempt is observable to the
        // breaker (liquidation is genuinely not working).
        x.setPrice("AAPLx", 0, block.timestamp);
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 0, "zero quote never liquidates with no floor");
        assertEq(bot.consecutiveFailures(), 1, "unusable quote is an observable failed attempt");
        bot.resetCircuitBreaker();

        // Future-dated quote: rejected instead of underflowing the age check.
        x.setPrice("AAPLx", 200e8, block.timestamp + 100);
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 0, "future stamp rejected");
        bot.resetCircuitBreaker();

        // Stale quote: older than XSTOCK_PRICE_MAX_AGE.
        x.setPrice("AAPLx", 200e8, block.timestamp - bot.XSTOCK_PRICE_MAX_AGE() - 1);
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 0, "stale quote rejected");
        bot.resetCircuitBreaker();

        // A usable quote (exactly at the age limit) liquidates with a real floor.
        x.setPrice("AAPLx", 200e8, block.timestamp - bot.XSTOCK_PRICE_MAX_AGE());
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 1, "usable quote liquidates");
        assertGt(x.lastMinCollateralOut(), 0, "a real floor was enforced");
        assertEq(bot.consecutiveFailures(), 0, "success resets the breaker");
    }

    /// VK-L04: the liquidatability flag was computed at checkUpkeep time; the
    /// executor must re-validate it against the world as it is now.
    function test_review_l04_position_liquidatability_rechecked_at_execution() public {
        (Automation bot, MockXStocks x) = _liquidationAutomation();
        x.addStock("AAPLx", 200e8);
        x.setBalance(address(vault), "AAPLx", 100e18);
        x.setLiquidatable("AAPLx", true);

        bytes memory data = abi.encode(bot.DATA_VERSION(), bot.TRIGGER_LIQUIDATION(), uint256(1));

        // The mask says liquidate; the position has since recovered.
        x.setLiquidatable("AAPLx", false);
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 0, "healthy position never liquidated from a stale mask");

        x.setLiquidatable("AAPLx", true);
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 1, "executes once liquidatable again");
    }

    /// VK-L05: selection bits span indices 0..MAX_CHECK_ASSETS-1, but the executor
    /// used to loop only to MAX_LIQUIDATION_BATCH with no cursor — indices ≥ 5 were
    /// unreachable forever. The cap now counts *attempted* positions, so the
    /// remainder is reached on the next upkeep.
    function test_review_l05_high_index_positions_are_reachable_across_upkeeps() public {
        (Automation bot, MockXStocks x) = _liquidationAutomation();

        string[7] memory symbols = ["S0", "S1", "S2", "S3", "S4", "S5", "S6"];
        for (uint256 i; i < 7; ++i) {
            x.addStock(symbols[i], 200e8);
            x.setBalance(address(vault), symbols[i], 100e18);
            x.setLiquidatable(symbols[i], true);
        }

        uint256 allBits = (1 << 7) - 1; // every index selected
        bytes memory data = abi.encode(bot.DATA_VERSION(), bot.TRIGGER_LIQUIDATION(), allBits);

        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), bot.MAX_LIQUIDATION_BATCH(), "batch cap respected on the first upkeep");

        // The first batch zeroed positions 0..4; the SAME mask now reaches 5 and 6.
        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 7, "high-index positions reached on the next upkeep");

        bot.performUpkeep(data);
        assertEq(x.liquidateCalls(), 7, "nothing left to do");
    }
}

/// @dev Minimal controllable stand-in for the xStocks protocol: only the five
///      functions `Automation` calls, with inspectable liquidation outcomes.
contract MockXStocks {
    struct Stock {
        uint256 price; // 8-decimal USD
        uint256 updatedAt;
        bool liquidatable;
    }

    mapping(string => Stock) internal _stocks;
    mapping(address => mapping(string => uint256)) internal _balances;
    string[] internal _symbols;

    uint256 public liquidateCalls;
    string public lastSymbol;
    uint256 public lastMinCollateralOut;
    bool public revertLiquidate;

    function addStock(string calldata symbol, uint256 price_) external {
        if (_stocks[symbol].updatedAt == 0) _symbols.push(symbol);
        _stocks[symbol].price = price_;
        _stocks[symbol].updatedAt = block.timestamp;
    }

    function setPrice(string calldata symbol, uint256 price_, uint256 updatedAt_) external {
        _stocks[symbol].price = price_;
        _stocks[symbol].updatedAt = updatedAt_;
    }

    function setBalance(address owner, string calldata symbol, uint256 amount) external {
        _balances[owner][symbol] = amount;
    }

    function setLiquidatable(string calldata symbol, bool value) external {
        _stocks[symbol].liquidatable = value;
    }

    function setRevertLiquidate(bool value) external {
        revertLiquidate = value;
    }

    function getSupportedStocks() external view returns (string[] memory) {
        return _symbols;
    }

    function xStockBalanceOf(address owner, string calldata symbol) external view returns (uint256) {
        return _balances[owner][symbol];
    }

    function isPositionLiquidatable(address, string calldata symbol) external view returns (bool) {
        return _stocks[symbol].liquidatable;
    }

    function getStockPrice(string calldata symbol) external view returns (uint256, uint256) {
        Stock storage s = _stocks[symbol];
        return (s.price, s.updatedAt);
    }

    function liquidate(address owner, string calldata symbol, uint256 amount, uint256 minCollateralOut)
        external
        returns (uint256 collateralSeized, uint256)
    {
        if (revertLiquidate) revert("MockXStocks: liquidate failed");
        ++liquidateCalls;
        lastSymbol = symbol;
        lastMinCollateralOut = minCollateralOut;
        // A real liquidation takes the whole position.
        _balances[owner][symbol] = 0;
        return (amount, 0);
    }
}
