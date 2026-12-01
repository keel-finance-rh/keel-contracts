// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Keel} from "./Keel.sol";

/// @title KeelFactory
/// @notice One Keel per wallet, created & configured in a single tx, then ownership is handed
///         straight to the user. The factory keeps no rights over a user's vault.
///         Each vault has its own agent wallet (chosen by the user); ETH sent with createVault is
///         forwarded to that agent as starting gas. Ownable only marks the platform admin (for the UI).
/// @dev The whitelist is set once in the constructor and cannot be changed, so an attacker vault
///      can never get in through the factory. TESTNET PROTOTYPE — NOT AUDITED.
contract KeelFactory is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable asset;
    /// @notice Passed to every Keel this factory creates (0 = no cap).
    uint256 public immutable depositCap;

    address[] private _whitelist;
    address[] private _vaults;
    mapping(address => address) public vaultOf;

    event VaultCreated(address indexed user, address indexed vault, uint8 personaId);

    error AlreadyHasVault(address vault);
    error BadRiskTier();
    error BadAgentDays();
    error ZeroLimit();
    error ZeroAddress();
    error BadAgent();
    error GasForwardFailed();

    constructor(IERC20 asset_, address[] memory whitelist_, uint256 depositCap_) Ownable(msg.sender) {
        if (address(asset_) == address(0)) revert ZeroAddress();
        asset = asset_;
        depositCap = depositCap_;
        _whitelist = whitelist_;
    }

    function createVault(
        uint8 personaId,
        uint8 maxRiskTier,
        uint256 maxPerTx,
        uint256 dailyLimit,
        uint64 agentDays,
        uint256 depositAmount,
        address agent
    ) external payable nonReentrant returns (address vault) {
        if (vaultOf[msg.sender] != address(0)) revert AlreadyHasVault(vaultOf[msg.sender]);
        if (agent == address(0) || agent == msg.sender || agent == address(this)) revert BadAgent();
        if (maxRiskTier < 1 || maxRiskTier > 5) revert BadRiskTier();
        if (agentDays < 1 || agentDays > 30) revert BadAgentDays();
        if (maxPerTx == 0 || dailyLimit == 0) revert ZeroLimit();

        Keel g = new Keel(asset, address(this), depositCap);
        vault = address(g);
        vaultOf[msg.sender] = vault;
        _vaults.push(vault);

        for (uint256 i; i < _whitelist.length; ++i) g.setVault(_whitelist[i], true);
        g.setPersona(personaId, maxRiskTier);
        g.setLimits(maxPerTx, dailyLimit);
        g.setAgent(agent, uint64(block.timestamp) + agentDays * 1 days);

        if (depositAmount > 0) {
            asset.safeTransferFrom(msg.sender, address(this), depositAmount);
            asset.forceApprove(vault, depositAmount);
            g.ownerDeposit(depositAmount);
        }

        g.transferOwnership(msg.sender);
        emit VaultCreated(msg.sender, vault, personaId);

        if (msg.value > 0) {
            (bool ok,) = agent.call{value: msg.value}("");
            if (!ok) revert GasForwardFailed();
        }
    }

    // ------------------------------------------------------------------ views
    function whitelistedVaults() external view returns (address[] memory) {
        return _whitelist;
    }

    function allVaults() external view returns (address[] memory) {
        return _vaults;
    }

    function vaultsLength() external view returns (uint256) {
        return _vaults.length;
    }

    function vaultsSlice(uint256 start, uint256 count) external view returns (address[] memory out) {
        uint256 n = _vaults.length;
        if (start >= n) return new address[](0);
        if (count > n - start) count = n - start;
        out = new address[](count);
        for (uint256 i; i < count; ++i) out[i] = _vaults[start + i];
    }
}
