// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Script, console2 } from "forge-std/Script.sol";
import { VaultKeeper } from "../src/VaultKeeper.sol";
import { IVaultKeeper } from "../src/interfaces/IVaultKeeper.sol";
import { Automation } from "../src/Automation.sol";
import { PriceFeed } from "../src/PriceFeed.sol";
import { MockERC20 } from "../src/MockERC20.sol";
import { MockPriceFeed } from "../src/MockPriceFeed.sol";
import { MockSwapRouter } from "../src/MockSwapRouter.sol";

/// @title Deploy
/// @notice Deploys the VaultKeeper stack.
///
/// @dev Usage (local / testnet demo stack):
///   PRIVATE_KEY=<key> forge script script/Deploy.s.sol:Deploy \
///       --rpc-url http://127.0.0.1:8545 --broadcast
///
///   Optional environment variables (all have defaults):
///     VAULT_NAME, VAULT_SYMBOL, REBALANCE_INTERVAL, MANIFEST_PATH
///
///   On chain id 31337 the script also deploys mock assets, a mock oracle and a
///   mock swap router, seeds prices and funds the router so rebalances execute.
///
/// @dev Usage (any other chain — production wiring, contracts come from env):
///   PRIVATE_KEY=<key> \
///   DEPOSIT_ASSET=0x… PRICE_FEED=0x… SWAP_ROUTER=0x… \
///   STRATEGY_ASSET_1=0x… STRATEGY_WEIGHT_1=6000 \
///   STRATEGY_ASSET_2=0x… STRATEGY_WEIGHT_2=4000 \
///   [AUTOMATION_FORWARDER=0x…] [VAULT_NAME=…] [VAULT_SYMBOL=…] \
///   [REBALANCE_INTERVAL=3600] [MANIFEST_PATH=deployments/<chainId>.json] \
///   forge script script/Deploy.s.sol:Deploy --rpc-url <rpc> --broadcast
///
///   Every env address must already contain deployed code, the weights must sum
///   to 10000 with each leg <= 9000, and the price feed must already be serving
///   fresh prices for both strategy legs (the vault constructor re-validates).
///   No mock is ever deployed off chain 31337.
///
/// @dev IMPORTANT: this script never references `address(this)`. Foundry rejects
///      that in script contracts ("Script contracts are ephemeral"), which is what
///      broke every previous deployment script in this repository.
contract Deploy is Script {
    struct Deployment {
        address deployer;
        address depositAsset;
        address asset1;
        address asset2;
        address priceFeed;
        address router;
        address vault;
        address automation;
        uint256 chainId;
    }

    function run() external returns (Deployment memory d) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        d.deployer = vm.addr(pk);
        d.chainId = block.chainid;

        string memory name = vm.envOr("VAULT_NAME", string("VaultKeeper"));
        string memory symbol = vm.envOr("VAULT_SYMBOL", string("VKP"));
        uint256 interval = vm.envOr("REBALANCE_INTERVAL", uint256(3_600));
        string memory manifestPath =
            vm.envOr("MANIFEST_PATH", string.concat("deployments/", vm.toString(d.chainId), ".json"));

        vm.startBroadcast(pk);

        uint256 weight1;
        uint256 weight2;

        if (d.chainId == 31337) {
            // ── Local demo stack: mocks, seeded prices, funded venue ───────
            MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
            MockERC20 apple = new MockERC20("Apple xStock", "AAPLx", 18);
            MockERC20 microsoft = new MockERC20("Microsoft xStock", "MSFTx", 18);

            MockPriceFeed feed = new MockPriceFeed(18);
            feed.setPrice(address(apple), 200e18);
            feed.setPrice(address(microsoft), 300e18);

            MockSwapRouter router = new MockSwapRouter();
            router.setPair(address(usdc), address(apple), 1e18, 200e18);
            router.setPair(address(usdc), address(microsoft), 1e18, 300e18);
            apple.mint(address(router), 1_000_000e18);
            microsoft.mint(address(router), 1_000_000e18);
            // Sells (xStock -> USDC) need the router to hold the quote asset too;
            // without this the "sell an overweight leg" path of `rebalance()` reverts
            // on a fresh deployment while buys keep working.
            usdc.mint(address(router), 100_000_000e6);

            d.depositAsset = address(usdc);
            d.asset1 = address(apple);
            d.asset2 = address(microsoft);
            d.priceFeed = address(feed);
            d.router = address(router);
            weight1 = 5_000;
            weight2 = 5_000;
        } else {
            // ── Production wiring: everything real comes from the environment ─
            d.depositAsset = vm.envAddress("DEPOSIT_ASSET");
            d.priceFeed = vm.envAddress("PRICE_FEED");
            d.router = vm.envAddress("SWAP_ROUTER");
            d.asset1 = vm.envAddress("STRATEGY_ASSET_1");
            d.asset2 = vm.envAddress("STRATEGY_ASSET_2");
            weight1 = vm.envUint("STRATEGY_WEIGHT_1");
            weight2 = vm.envUint("STRATEGY_WEIGHT_2");

            _requireCode(d.depositAsset, "DEPOSIT_ASSET");
            _requireCode(d.priceFeed, "PRICE_FEED");
            _requireCode(d.router, "SWAP_ROUTER");
            _requireCode(d.asset1, "STRATEGY_ASSET_1");
            _requireCode(d.asset2, "STRATEGY_ASSET_2");

            // Fail fast on configuration the vault constructor would reject anyway —
            // before any transaction is signed.
            if (weight1 > 9_000 || weight2 > 9_000 || weight1 + weight2 != 10_000) {
                revert("Deploy: weights must sum to 10000 with each leg <= 9000");
            }
            if (d.asset1 == d.asset2) revert("Deploy: strategy legs must differ");
            if (d.asset1 == d.depositAsset || d.asset2 == d.depositAsset) {
                revert("Deploy: strategy legs must differ from the deposit asset");
            }
            console2.log("Production mode: no mocks deployed; feed must serve fresh prices.");
        }

        // ── Vault ──────────────────────────────────────────────────────────
        address[] memory assets = new address[](2);
        assets[0] = d.asset1;
        assets[1] = d.asset2;

        uint256[] memory weights = new uint256[](2);
        weights[0] = weight1;
        weights[1] = weight2;

        VaultKeeper vault = new VaultKeeper(
            name,
            symbol,
            d.depositAsset,
            d.priceFeed,
            d.router,
            IVaultKeeper.Strategy({assets: assets, weights: weights}),
            d.deployer
        );

        // ── Keeper ─────────────────────────────────────────────────────────
        address forwarder = vm.envOr("AUTOMATION_FORWARDER", address(0));
        Automation automation = new Automation(address(vault), forwarder, d.deployer, interval);

        // Without this every upkeep reverts with Unauthorized("KEEPER") until the
        // circuit breaker locks the vault out of its own rebalances.
        vault.setKeeper(address(automation));

        vm.stopBroadcast();

        d.vault = address(vault);
        d.automation = address(automation);

        _writeManifest(d, manifestPath);
        _log(d);
    }

    function _requireCode(address target, string memory label) internal view {
        if (target == address(0) || target.code.length == 0) {
            revert(string.concat("Deploy: ", label, " has no code"));
        }
    }

    /// @dev Writes the deployment manifest next to the broadcast artifacts.
    function _writeManifest(Deployment memory d, string memory manifestPath) internal {
        string memory json = string.concat(
            "{\n",
            '  "chainId": ',
            vm.toString(d.chainId),
            ",\n",
            '  "deployer": "',
            vm.toString(d.deployer),
            '",\n',
            '  "depositAsset": "',
            vm.toString(d.depositAsset),
            '",\n',
            '  "asset1": "',
            vm.toString(d.asset1),
            '",\n',
            '  "asset2": "',
            vm.toString(d.asset2),
            '",\n',
            '  "priceFeed": "',
            vm.toString(d.priceFeed),
            '",\n',
            '  "router": "',
            vm.toString(d.router),
            '",\n',
            '  "vault": "',
            vm.toString(d.vault),
            '",\n',
            '  "automation": "',
            vm.toString(d.automation),
            '"\n',
            "}\n"
        );

        // `vm.writeFile` does not create parent directories, so a fresh checkout (no
        // `deployments/` folder yet) would revert here and lose the whole broadcast.
        vm.createDir("deployments", true);
        vm.writeFile(manifestPath, json);
        console2.log("Manifest written to", manifestPath);
    }

    function _log(Deployment memory d) internal pure {
        console2.log("");
        console2.log("========== VaultKeeper deployed ==========");
        console2.log("Chain id  :", d.chainId);
        console2.log("Deployer  :", d.deployer);
        console2.log("Deposit   :", d.depositAsset);
        console2.log("Asset 1   :", d.asset1);
        console2.log("Asset 2   :", d.asset2);
        console2.log("PriceFeed :", d.priceFeed);
        console2.log("Router    :", d.router);
        console2.log("Vault     :", d.vault);
        console2.log("Automation:", d.automation);
        console2.log("==========================================");
        console2.log("");
    }
}
