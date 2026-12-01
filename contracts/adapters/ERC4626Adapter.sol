// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title ERC4626Adapter
/// @notice Lets a Keel use any standard ERC-4626 vault (Morpho, Aave wrappers, Yearn, ...) as a
///         whitelisted yield vault, through Keel's small IYieldVault interface.
/// @dev Safety properties (kept by construction, covered by test/ERC4626Adapter.test.ts):
///      - assets only go back to the depositor that owns them (`withdraw` pays msg.sender, from msg.sender's shares);
///      - the adapter owner has NO path to user funds: it can only update the displayed APR;
///      - no allowance is left on the target vault after a deposit.
///      Each depositor's position is tracked in target-vault shares, so depositors are isolated from each other.
///      TESTNET PROTOTYPE — NOT AUDITED.
contract ERC4626Adapter is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC4626 public immutable target;
    IERC20 public immutable asset;
    string public name;
    uint8 public immutable riskTier; // 1 = safest ... 5 = riskiest, set by whoever curates the whitelist
    /// @notice Display/agent hint only. shortcut: set by the owner; replace with an on-chain rate oracle before mainnet.
    uint256 public aprBps;
    mapping(address => uint256) public sharesOf;

    event Deposited(address indexed user, uint256 assets, uint256 shares);
    event Withdrawn(address indexed user, uint256 assets, uint256 shares);
    event AprChanged(uint256 aprBps);

    error ZeroAmount();
    error BadRiskTier();

    constructor(IERC4626 target_, string memory name_, uint8 riskTier_, uint256 aprBps_) Ownable(msg.sender) {
        if (riskTier_ < 1 || riskTier_ > 5) revert BadRiskTier();
        target = target_;
        asset = IERC20(target_.asset());
        name = name_;
        riskTier = riskTier_;
        aprBps = aprBps_;
    }

    /// @notice Assets `user` could withdraw right now (rounded down, so a full exit with this amount never reverts).
    function balanceOf(address user) external view returns (uint256) {
        return target.previewRedeem(sharesOf[user]);
    }

    function deposit(uint256 assets) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert ZeroAmount();
        asset.safeTransferFrom(msg.sender, address(this), assets);
        asset.forceApprove(address(target), assets);
        shares = target.deposit(assets, address(this));
        asset.forceApprove(address(target), 0);
        sharesOf[msg.sender] += shares;
        emit Deposited(msg.sender, assets, shares);
    }

    function withdraw(uint256 assets) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert ZeroAmount();
        shares = target.previewWithdraw(assets);
        sharesOf[msg.sender] -= shares; // reverts (underflow) when asking for more than your own position
        target.withdraw(assets, msg.sender, address(this));
        emit Withdrawn(msg.sender, assets, shares);
    }

    function setApr(uint256 aprBps_) external onlyOwner {
        aprBps = aprBps_;
        emit AprChanged(aprBps_);
    }
}
