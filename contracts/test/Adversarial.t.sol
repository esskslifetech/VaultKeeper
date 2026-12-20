// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { VaultKeeper } from "../src/VaultKeeper.sol";
import { AsyncVaultKeeper } from "../src/AsyncVaultKeeper.sol";
import { PriceFeed } from "../src/PriceFeed.sol";
import { IVaultKeeper, IStockPriceFeed } from "../src/interfaces/IVaultKeeper.sol";
import { MockERC20 } from "../src/MockERC20.sol";
import { MockPriceFeed } from "../src/MockPriceFeed.sol";
import { MockSwapRouter } from "../src/MockSwapRouter.sol";

/// @dev Feed whose `lastUpdate` lies in the future — time-travel oracle attack.
contract FutureDatedPriceFeed is IStockPriceFeed {
    mapping(address => uint256) public price;
    mapping(address => uint256) public updatedAt;
    uint8 public immutable override decimals;
    uint256 public timeOffset;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    function setPrice(address asset, uint256 p) external {
        price[asset] = p;
        updatedAt[asset] = block.timestamp;
    }

    function setTimeOffset(uint256 offset) external {
        timeOffset = offset;
    }

    function getPrice(address asset) external view override returns (uint256) {
        return price[asset];
    }

    function lastUpdate(address asset) external view override returns (uint256) {
        return updatedAt[asset] + timeOffset;
    }

    function stalenessThreshold() external pure override returns (uint256) {
        return 365 days;
    }

    function isPriceFresh(address asset) external view override returns (bool) {
        return price[asset] > 0;
    }
}

    /// @dev Deposit asset that re-enters the vault from inside `transfer`.
    contract ReentrantERC20 is MockERC20 {
        address public reenterTarget;
        bytes public reenterData;
        bool public hookEnabled;
        bool public reenterSucceeded;

        constructor(string memory name_, string memory symbol_, uint8 decimals_)
            MockERC20(name_, symbol_, decimals_)
        { }

        function arm(address target, bytes calldata data) external {
            reenterTarget = target;
            reenterData = data;
            hookEnabled = true;
            reenterSucceeded = false;
        }

        function _update(address from, address to, uint256 value) internal override {
            super._update(from, to, value);
            if (hookEnabled && reenterTarget != address(0) && to != address(0)) {
                hookEnabled = false; // single-shot
                (bool ok,) = reenterTarget.call(reenterData);
                reenterSucceeded = ok;
            }
        }
    }

    /// @notice Adversarial and boundary testing: hostile inputs, hostile tokens,
    ///         hostile oracles, hostile callers.
    contract AdversarialTest is Test {
        MockERC20 internal usdc;
        MockERC20 internal aapl;
        MockERC20 internal msft;
        MockPriceFeed internal feed;
        MockSwapRouter internal router;
        VaultKeeper internal vault;
        AsyncVaultKeeper internal asyncVault;

        address internal keeper = address(0xB0B);
        address internal user = address(0xA11CE);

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
            asyncVault = new AsyncVaultKeeper(
                "Async VaultKeeper",
                "aVKP",
                address(usdc),
                address(feed),
                address(router),
                IVaultKeeper.Strategy({ assets: assets, weights: weights }),
                address(this)
            );
            asyncVault.setKeeper(keeper);

            usdc.mint(user, 10_000_000e6);
            vm.startPrank(user);
            usdc.approve(address(vault), type(uint256).max);
            usdc.approve(address(asyncVault), type(uint256).max);
            vm.stopPrank();
        }

        // ── hostile decimals (VK-M02) ──────────────────────────────────────────

        function test_adversarial_deposit_asset_decimals_above_cap_rejected() public {
            MockERC20 wild = new MockERC20("Wild", "WILD", 37);

            vm.expectRevert(abi.encodeWithSelector(VaultKeeper.InvalidParameter.selector, "depositDecimals", 37));
            new VaultKeeper(
                "Bad",
                "BAD",
                address(wild),
                address(feed),
                address(router),
                IVaultKeeper.Strategy({ assets: _one(address(aapl)), weights: _oneWeight(5_000) }),
                address(this)
            );
        }

        function test_adversarial_strategy_leg_decimals_above_cap_rejected() public {
            MockERC20 wild = new MockERC20("Wild", "WILD", 37);
            address[] memory assets = new address[](2);
            assets[0] = address(wild);
            assets[1] = address(aapl);
            uint256[] memory weights = new uint256[](2);
            weights[0] = 9_000; // passes per-leg cap; decimals check must still fire
            weights[1] = 1_000;

            vm.expectRevert(abi.encodeWithSelector(VaultKeeper.InvalidParameter.selector, "assetDecimals", 37));
            vault.setStrategy(assets, weights);
        }

        // ── hostile price magnitudes (VK-M03) ──────────────────────────────────

        function test_adversarial_absurd_price_rejected_and_boundary_accepted() public {
            // Give the vault a live strategy AND a position: valuation only consults
            // the oracle for legs with a balance, so an empty book would never trip
            // the price guard.
            address[] memory stratAssets = new address[](2);
            stratAssets[0] = address(aapl);
            stratAssets[1] = address(msft);
            uint256[] memory stratWeights = new uint256[](2);
            stratWeights[0] = 5_000;
            stratWeights[1] = 5_000;
            vault.setStrategy(stratAssets, stratWeights);
            aapl.mint(address(vault), 100e18); // position to value

            uint256 huge = 10 ** 40 + 1; // strictly above the cap
            feed.setPrice(address(aapl), huge);

            vm.expectRevert(abi.encodeWithSelector(VaultKeeper.PriceOutOfRange.selector, address(aapl), huge));
            vm.prank(user);
            vault.deposit(1_000e6, user);

            // One tick below the cap must still work end to end (the guard is `>= 1e40`).
            feed.setPrice(address(aapl), 10 ** 40 - 1);
            vm.prank(user);
            vault.deposit(1_000e6, user);
            assertGt(vault.totalAssets(), 0);
        }

        // ── hostile oracle timestamps ──────────────────────────────────────────

        function test_adversarial_future_dated_oracle_is_not_fresh() public {
            FutureDatedPriceFeed lying = new FutureDatedPriceFeed(18);
            lying.setPrice(address(aapl), 200e18);
            lying.setPrice(address(msft), 300e18);
            lying.setTimeOffset(1_000); // lastUpdate 1000s in the future

            vm.expectRevert(
                abi.encodeWithSelector(
                    VaultKeeper.StalePrice.selector, address(aapl), block.timestamp + 1_000, 365 days
                )
            );
            vault.setPriceFeed(address(lying));

            // Once the lie is corrected, adoption works again.
            lying.setTimeOffset(0);
            vault.setPriceFeed(address(lying));
        }

        function test_adversarial_zero_timestamp_oracle_is_not_fresh() public {
            MockPriceFeed empty = new MockPriceFeed(18); // never stamped: no price yet

            vm.expectRevert(abi.encodeWithSelector(VaultKeeper.PriceUnavailable.selector, address(aapl)));
            vault.setPriceFeed(address(empty));
        }

        // ── reentrancy (guards on every entry point) ───────────────────────────

        function test_adversarial_reentrant_token_cannot_reenter_vault() public {
            ReentrantERC20 evil = new ReentrantERC20("Evil", "EVIL", 6);
            evil.mint(address(router), 10_000_000e18);
            router.setPair(address(evil), address(usdc), 1e18, 1e18);
            feed.setPrice(address(evil), 1e18);

            // The deposit asset itself is hostile: every deposit/exit moves it via
            // `transfer`, which is exactly where the reentrant call fires from.
            // The strategy holds benign legs so `evil` is never a strategy member.
            address[] memory assets = new address[](2);
            assets[0] = address(aapl);
            assets[1] = address(msft);
            uint256[] memory weights = new uint256[](2);
            weights[0] = 9_000;
            weights[1] = 1_000;
            VaultKeeper evilVault = new VaultKeeper(
                "Evil Vault",
                "EV",
                address(evil),
                address(feed),
                address(router),
                IVaultKeeper.Strategy({ assets: assets, weights: weights }),
                address(this)
            );
            evilVault.setKeeper(keeper);

            evil.mint(user, 10_000e6);
            vm.startPrank(user);
            evil.approve(address(evilVault), type(uint256).max);
            // Give the token contract itself a share balance so the reentrant call
            // would be a *valid* redeem if the guard were missing.
            evilVault.deposit(1_000e6, address(evil)); // shares minted to the token
            evilVault.deposit(5_000e6, user); // shares to the user
            vm.stopPrank();

            // Arm the token: during the user's exit, re-enter with a full redeem
            // from the token's own share balance.
            evil.arm(address(evilVault), abi.encodeCall(evilVault.redeem, (1e18, address(evil), address(evil))));

            vm.prank(user);
            evilVault.withdraw(100e6, user, user); // outer call succeeds…

            assertFalse(evil.reenterSucceeded(), "reentrant redeem must be blocked");
            // …and the user still holds their shares minus the burned amount.
            assertGt(evilVault.balanceOf(user), 0);
        }

        // ── VK-M01: migration fuzz ─────────────────────────────────────────────

        function test_fuzz_m01_migration_never_moves_nav(uint8 seed) public {
            vm.prank(user);
            vault.deposit(100_000e6, user);

            (address[] memory assets, uint256[] memory weights) = _validMigration(seed);
            uint256 navBefore = vault.totalAssets();

            vm.prank(address(this));
            vault.setStrategy(assets, weights);

            assertEq(vault.totalAssets(), navBefore, "VK-M01: migration must preserve NAV");
        }

        // ── VK-L02: preview bounds fuzz ────────────────────────────────────────

        function test_fuzz_l02_withdraw_and_redeem_previews_bound_execution(uint256 elapsed, uint256 amountSeed)
            public
        {
            vault.setManagementFee(1_000); // max rate so time matters
            vm.prank(user);
            vault.deposit(500_000e6, user);
            vm.warp(block.timestamp + bound(elapsed, 1, 10 * 365 days));

            // Withdraw side.
            uint256 bal = vault.balanceOf(user);
            uint256 maxAssets = vault.convertToAssets(bal / 2);
            uint256 assets = bound(amountSeed, 1, maxAssets == 0 ? 1 : maxAssets);
            if (maxAssets == 0) return;
            uint256 previewed = vault.previewWithdraw(assets);
            vm.prank(user);
            uint256 burned = vault.withdraw(assets, user, user);
            assertLe(burned, previewed, "VK-L02: withdraw burned above preview");

            // Redeem side.
            bal = vault.balanceOf(user);
            if (bal == 0) return;
            uint256 shares = bound(amountSeed >> 32, 1, bal);
            uint256 previewedAssets = vault.previewRedeem(shares);
            vm.prank(user);
            uint256 paid = vault.redeem(shares, user, user);
            assertLe(paid, previewedAssets, "VK-L02: redeem paid above preview");
        }

        // ── VK-H02: request stays funded across a crash ────────────────────────

        function test_fuzz_h02_redemption_request_survives_price_crash(uint256 dropSeed) public {
            // Manual fulfillment mode: request -> fulfill -> claim.
            vm.prank(user);
            asyncVault.requestDeposit(500_000e6, user, user);
            address[] memory fulfillList = new address[](1);
            fulfillList[0] = user;
            vm.prank(keeper);
            asyncVault.fulfillDeposits(fulfillList);
            vm.prank(user);
            asyncVault.deposit(500_000e6, user);
            vm.prank(keeper);
            asyncVault.rebalance();

            // Price the request in shares (the offset-based share scale makes a fixed
            // lot like 10_000e18 arbitrary): a fifth of the position.
            uint256 sharesToRequest = asyncVault.balanceOf(user) / 5;
            vm.prank(user);
            asyncVault.requestRedeem(sharesToRequest, user, user);
            address[] memory list = new address[](1);
            list[0] = user;
            vm.prank(keeper);
            asyncVault.fulfillRedeems(list);

            // Crash the book by up to 95% after the payout was already fixed.
            uint256 drop = bound(dropSeed, 1, 95);
            feed.setPrice(address(aapl), (feed.price(address(aapl)) * (100 - drop)) / 100);
            feed.setPrice(address(msft), (feed.price(address(msft)) * (100 - drop)) / 100);

            uint256 owed = asyncVault.claimableRedeemAssets(user);
            assertGe(usdc.balanceOf(address(asyncVault)), owed, "VK-H02: fixed payout still cash-backed");

            uint256 balanceBefore = usdc.balanceOf(user);
            vm.prank(user);
            uint256 paid = asyncVault.redeem(sharesToRequest, user, user);
            assertEq(paid, owed, "VK-H02: claim pays the fixed amount");
            assertEq(usdc.balanceOf(user) - balanceBefore, paid, "cash arrived");
        }

        // ── VK-L06: valuation round-trip fuzz across decimals ──────────────────

        function test_fuzz_l06_valuation_round_trip_matches_reference(
            uint8 decSeed,
            uint256 priceSeed,
            uint256 amountSeed
        ) public {
            uint8 decimals_ = uint8(bound(decSeed, 0, 36));
            MockERC20 token = new MockERC20("Weird Decimals", "WRD", decimals_);
            uint256 price = bound(priceSeed, 1, 10 ** 24); // 18-dec chainlink scale, under the 1e40 cap

            feed.setPrice(address(token), price);
            router.setPair(address(usdc), address(token), 1e18, price);
            token.mint(address(router), 10 ** uint256(decimals_) * 1_000_000);

            address[] memory assets = new address[](2);
            assets[0] = address(token);
            assets[1] = address(aapl);
            uint256[] memory weights = new uint256[](2);
            weights[0] = 9_000;
            weights[1] = 1_000;
            VaultKeeper decVault = new VaultKeeper(
                "Decimals Vault",
                "DV",
                address(usdc),
                address(feed),
                address(router),
                IVaultKeeper.Strategy({ assets: assets, weights: weights }),
                address(this)
            );

            // Exact reference value, computed in plain integer arithmetic — this is
            // the review's independent formula, not the vault's mulDiv path.
            uint256 amount = bound(amountSeed, 1, 10 ** 12);
            uint256 denominator = 10 ** (18 + uint256(decimals_));
            uint256 expectedValue = amount * price * 1_000_000 / denominator;

            // Direct donation: the valuation walk has no trade or fee noise.
            token.mint(address(decVault), amount);

            IVaultKeeper.StrategySnapshot[] memory sn = decVault.strategyBreakdown();
            assertEq(sn[0].valueInDepositAsset, expectedValue, "VK-L06: valuation matches the exact reference formula");
            assertEq(decVault.totalAssets(), expectedValue, "VK-L06: NAV equals the reference");
        }

        // ── helpers ────────────────────────────────────────────────────────────

        function _one(address asset) internal pure returns (address[] memory a) {
            a = new address[](1);
            a[0] = asset;
        }

        function _oneWeight(uint256 w) internal pure returns (uint256[] memory x) {
            x = new uint256[](1);
            x[0] = w;
        }

        function _validMigration(uint8 seed) internal view returns (address[] memory assets, uint256[] memory weights) {
            uint256 variant = seed % 3;
            assets = new address[](2);
            weights = new uint256[](2);
            if (variant == 0) {
                assets[0] = address(aapl);
                assets[1] = address(msft);
                weights[0] = 6_000;
                weights[1] = 4_000;
            } else if (variant == 1) {
                assets[0] = address(msft);
                assets[1] = address(aapl);
                weights[0] = 7_000;
                weights[1] = 3_000;
            } else {
                assets[0] = address(aapl);
                assets[1] = address(msft);
                weights[0] = 5_000;
                weights[1] = 5_000;
            }
        }
    }
