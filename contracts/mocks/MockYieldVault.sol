// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice TESTNET ONLY. Mock yield vault that simulates a lending/LP protocol.
/// - Interest accrues over time according to `aprBps`.
/// - `timeScale` speeds up time for demos (e.g. 8760 = 1 real hour ≈ 1 year).
/// - Interest is paid from a token reserve minted to the vault at deploy time.
contract MockYieldVault is Ownable {
    using SafeERC20 for IERC20;

    uint256 private constant YEAR = 365 days;
    uint256 private constant ONE = 1e18;

    IERC20 public immutable asset;
    string public name;
    uint8 public immutable riskTier; // 1 = safest ... 5 = riskiest
    uint256 public aprBps; // 500 = 5% per year
    uint256 public timeScale; // time multiplier for demos

    uint256 public pricePerShare = ONE;
    uint256 public lastUpdate;
    uint256 public totalShares;
    mapping(address => uint256) public sharesOf;

    event Deposited(address indexed user, uint256 assets, uint256 shares);
    event Withdrawn(address indexed user, uint256 assets, uint256 shares);
    event AprChanged(uint256 aprBps);

    constructor(IERC20 asset_, string memory name_, uint8 riskTier_, uint256 aprBps_, uint256 timeScale_)
        Ownable(msg.sender)
    {
        require(riskTier_ >= 1 && riskTier_ <= 5, "risk 1-5");
        asset = asset_;
        name = name_;
        riskTier = riskTier_;
        aprBps = aprBps_;
        timeScale = timeScale_ == 0 ? 1 : timeScale_;
        lastUpdate = block.timestamp;
    }

    function currentPricePerShare() public view returns (uint256) {
        uint256 dt = (block.timestamp - lastUpdate) * timeScale;
        return pricePerShare + (pricePerShare * aprBps * dt) / (10_000 * YEAR);
    }

    function _accrue() internal {
        pricePerShare = currentPricePerShare();
        lastUpdate = block.timestamp;
    }

    function balanceOf(address user) external view returns (uint256) {
        return (sharesOf[user] * currentPricePerShare()) / ONE;
    }

    function deposit(uint256 assets) external returns (uint256 shares) {
        require(assets > 0, "zero");
        _accrue();
        shares = (assets * ONE) / pricePerShare;
        require(shares > 0, "dust");
        sharesOf[msg.sender] += shares;
        totalShares += shares;
        asset.safeTransferFrom(msg.sender, address(this), assets);
        emit Deposited(msg.sender, assets, shares);
    }

    function withdraw(uint256 assets) external returns (uint256 shares) {
        require(assets > 0, "zero");
        _accrue();
        shares = (assets * ONE + pricePerShare - 1) / pricePerShare; // round up
        require(sharesOf[msg.sender] >= shares, "insufficient");
        sharesOf[msg.sender] -= shares;
        totalShares -= shares;
        asset.safeTransfer(msg.sender, assets);
        emit Withdrawn(msg.sender, assets, shares);
    }

    /// @notice Simulates a change in market conditions.
    function setApr(uint256 aprBps_) external onlyOwner {
        _accrue();
        aprBps = aprBps_;
        emit AprChanged(aprBps_);
    }
}
