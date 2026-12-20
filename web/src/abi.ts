// Minimal human-readable ABIs for the calls this UI makes.
// The async ERC-7540 functions exist only when the configured vault address
// is an AsyncVaultKeeper — the UI probes `maxRequestDeposit` and degrades.

export const vaultAbi = [
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function totalAssets() view returns (uint256)",
  "function totalSupply() view returns (uint256)",
  "function balanceOf(address) view returns (uint256)",
  "function depositAsset() view returns (address)",
  "function depositDecimals() view returns (uint24)",
  "function paused() view returns (bool)",
  "function managementFee() view returns (uint24)",
  "function performanceFee() view returns (uint24)",
  "function keeper() view returns (address)",
  "function convertToAssets(uint256) view returns (uint256)",
  "function convertToShares(uint256) view returns (uint256)",
  "function previewDeposit(uint256) view returns (uint256)",
  "function previewRedeem(uint256) view returns (uint256)",
  "function strategyBreakdown() view returns (tuple(address asset, uint256 targetWeight, uint256 actualWeight, uint256 balance, uint256 valueInDepositAsset)[])",
  "function deposit(uint256 assets, address receiver) returns (uint256)",
  "function redeem(uint256 shares, address receiver, address owner) returns (uint256)",
  // ERC-7540 async layer (AsyncVaultKeeper only)
  "function maxRequestDeposit() view returns (uint256)",
  "function requestDeposit(uint256 assets, address controller, address owner) returns (uint256)",
  "function requestRedeem(uint256 shares, address controller, address owner) returns (uint256)",
  "function pendingDepositRequest(uint256 requestId, address controller) view returns (uint256)",
  "function claimableDepositRequest(uint256 requestId, address controller) view returns (uint256)",
  "function pendingRedeemRequest(uint256 requestId, address controller) view returns (uint256)",
  "function claimableRedeemRequest(uint256 requestId, address controller) view returns (uint256)",
  "function claimableRedeemAssets(address controller) view returns (uint256)",
  // Events (activity feed)
  "event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares)",
  "event Withdraw(address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares)",
  "event Rebalanced(uint256 timestamp, uint256 totalAssets, uint256 strategiesMoved)",
  "event FeesCollected(address indexed recipient, uint256 amount)",
] as const;

export const erc20Abi = [
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address owner, address spender) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
] as const;

export const priceFeedAbi = [
  "function getPrice(address asset) view returns (uint256 price, uint8 decimals, uint256 timestamp)",
  "function isAssetRegistered(address asset) view returns (bool)",
] as const;
