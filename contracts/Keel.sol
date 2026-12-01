// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IYieldVault {
    function asset() external view returns (address);
    function riskTier() external view returns (uint8);
    function deposit(uint256 assets) external returns (uint256);
    function withdraw(uint256 assets) external returns (uint256);
    function balanceOf(address user) external view returns (uint256);
}

/// @title Keel
/// @notice Brankas milik user. AI agent boleh MENGELOLA dana di dalamnya, tapi tidak pernah bisa
///         MENGELUARKAN dana. Semua batasan ditegakkan on-chain, jadi agent yang terkena prompt
///         injection, berhalusinasi, atau terjebak loop tetap terkurung di dalam aturan.
///
///         Invarian utama:
///         1. Dana hanya bisa mengalir Keel <-> vault yang di-whitelist owner.
///         2. Hanya owner yang bisa menarik dana keluar, dan owner selalu bisa menarik (bahkan saat pause).
///         3. Agent dibatasi: masa berlaku, limit per transaksi, limit harian, dan tier risiko maksimum
///            sesuai persona yang dipilih user.
///
/// @dev PROTOTIPE TESTNET — BELUM DIAUDIT. Jangan dipakai untuk dana sungguhan.
contract Keel is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------ storage
    IERC20 public immutable asset;
    /// @notice Max total funds the owner may deposit (0 = no cap). Fixed at creation.
    uint256 public immutable depositCap;

    address public agent;
    uint64 public agentExpiry;
    bool public paused;

    uint8 public personaId; // 0 = belum dipilih; 1..5 = persona (lihat agent/personas.ts)
    uint8 public maxRiskTier; // vault dengan riskTier di atas ini ditolak

    uint256 public maxPerTx;
    uint256 public dailyLimit;
    uint256 public windowStart;
    uint256 public spentInWindow;

    mapping(address => bool) public isAllowedVault;
    address[] public vaultList;

    // ------------------------------------------------------------------ events
    event AgentSet(address indexed agent, uint64 expiry);
    event AgentRevoked(address indexed agent);
    event VaultAllowed(address indexed vault, bool allowed);
    event LimitsSet(uint256 maxPerTx, uint256 dailyLimit);
    event PersonaSet(uint8 personaId, uint8 maxRiskTier);
    event PausedSet(bool paused);
    event AgentAction(string action, address indexed fromVault, address indexed toVault, uint256 amount);
    event OwnerDeposit(uint256 amount);
    event OwnerWithdraw(uint256 amount);

    // ------------------------------------------------------------------ errors
    error NotAgent();
    error AgentExpired();
    error IsPaused();
    error VaultNotAllowed(address vault);
    error RiskTooHigh(address vault, uint8 riskTier, uint8 maxAllowed);
    error ExceedsPerTx(uint256 amount, uint256 maxPerTx);
    error ExceedsDaily(uint256 requested, uint256 remaining);
    error WrongAsset();
    error ZeroAmount();
    error ExceedsDepositCap(uint256 totalAfter, uint256 cap);

    constructor(IERC20 asset_, address owner_, uint256 depositCap_) Ownable(owner_) {
        asset = asset_;
        depositCap = depositCap_;
        maxRiskTier = 1;
    }

    // ------------------------------------------------------------------ modifiers
    modifier onlyActiveAgent() {
        if (msg.sender != agent) revert NotAgent();
        if (block.timestamp >= agentExpiry) revert AgentExpired();
        if (paused) revert IsPaused();
        _;
    }

    // ------------------------------------------------------------------ owner: config
    function setAgent(address agent_, uint64 expiry) external onlyOwner {
        agent = agent_;
        agentExpiry = expiry;
        emit AgentSet(agent_, expiry);
    }

    function revokeAgent() external onlyOwner {
        emit AgentRevoked(agent);
        agent = address(0);
        agentExpiry = 0;
    }

    function setVault(address vault, bool allowed) external onlyOwner {
        if (allowed) {
            if (IYieldVault(vault).asset() != address(asset)) revert WrongAsset();
            if (!_inList(vault)) vaultList.push(vault);
        }
        isAllowedVault[vault] = allowed;
        emit VaultAllowed(vault, allowed);
    }

    function setLimits(uint256 maxPerTx_, uint256 dailyLimit_) external onlyOwner {
        maxPerTx = maxPerTx_;
        dailyLimit = dailyLimit_;
        emit LimitsSet(maxPerTx_, dailyLimit_);
    }

    /// @notice Persona = sifat trading agent. Tier risiko maksimum dikunci on-chain.
    function setPersona(uint8 personaId_, uint8 maxRiskTier_) external onlyOwner {
        require(maxRiskTier_ >= 1 && maxRiskTier_ <= 5, "risk 1-5");
        personaId = personaId_;
        maxRiskTier = maxRiskTier_;
        emit PersonaSet(personaId_, maxRiskTier_);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    // ------------------------------------------------------------------ owner: funds
    function ownerDeposit(uint256 amount) external onlyOwner nonReentrant {
        if (amount == 0) revert ZeroAmount();
        // Caps ownerDeposit only: a plain token transfer to this address is the owner's own choice and still exits normally.
        if (depositCap != 0) {
            uint256 after_ = totalAssets() + amount;
            if (after_ > depositCap) revert ExceedsDepositCap(after_, depositCap);
        }
        asset.safeTransferFrom(msg.sender, address(this), amount);
        emit OwnerDeposit(amount);
    }

    /// @notice Owner SELALU bisa keluar — tidak terpengaruh pause/limit.
    function ownerWithdraw(uint256 amount) external onlyOwner nonReentrant {
        asset.safeTransfer(owner(), amount);
        emit OwnerWithdraw(amount);
    }

    /// @notice Tarik dari vault mana pun yang pernah dipakai (termasuk yang sudah di-unlist).
    function ownerExitVault(address vault, uint256 amount) external onlyOwner nonReentrant {
        IYieldVault(vault).withdraw(amount);
    }

    // ------------------------------------------------------------------ agent actions
    /// @notice Pindahkan dana idle ke vault yang diizinkan.
    function allocate(address vault, uint256 amount) external onlyActiveAgent nonReentrant {
        _checkVault(vault);
        _consume(amount);
        _depositTo(vault, amount);
        emit AgentAction("allocate", address(0), vault, amount);
    }

    /// @notice Tarik dana dari vault kembali ke Keel (arah aman — tidak memakai kuota harian).
    function deallocate(address vault, uint256 amount) external onlyActiveAgent nonReentrant {
        if (!isAllowedVault[vault]) revert VaultNotAllowed(vault);
        if (amount == 0) revert ZeroAmount();
        IYieldVault(vault).withdraw(amount);
        emit AgentAction("deallocate", vault, address(0), amount);
    }

    /// @notice Pindahkan dana dari satu vault ke vault lain.
    function rebalance(address fromVault, address toVault, uint256 amount) external onlyActiveAgent nonReentrant {
        if (!isAllowedVault[fromVault]) revert VaultNotAllowed(fromVault);
        _checkVault(toVault);
        _consume(amount);
        IYieldVault(fromVault).withdraw(amount);
        _depositTo(toVault, amount);
        emit AgentAction("rebalance", fromVault, toVault, amount);
    }

    // ------------------------------------------------------------------ views
    function idle() public view returns (uint256) {
        return asset.balanceOf(address(this));
    }

    function totalAssets() public view returns (uint256 total) {
        total = idle();
        for (uint256 i; i < vaultList.length; ++i) {
            total += IYieldVault(vaultList[i]).balanceOf(address(this));
        }
    }

    function vaults() external view returns (address[] memory) {
        return vaultList;
    }

    function remainingDaily() public view returns (uint256) {
        if (block.timestamp >= windowStart + 1 days) return dailyLimit;
        return dailyLimit > spentInWindow ? dailyLimit - spentInWindow : 0;
    }

    // ------------------------------------------------------------------ internal
    function _checkVault(address vault) internal view {
        if (!isAllowedVault[vault]) revert VaultNotAllowed(vault);
        uint8 tier = IYieldVault(vault).riskTier();
        if (tier > maxRiskTier) revert RiskTooHigh(vault, tier, maxRiskTier);
    }

    function _consume(uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        if (amount > maxPerTx) revert ExceedsPerTx(amount, maxPerTx);
        if (block.timestamp >= windowStart + 1 days) {
            windowStart = block.timestamp;
            spentInWindow = 0;
        }
        uint256 remaining = dailyLimit > spentInWindow ? dailyLimit - spentInWindow : 0;
        if (amount > remaining) revert ExceedsDaily(amount, remaining);
        spentInWindow += amount;
    }

    function _depositTo(address vault, uint256 amount) internal {
        asset.forceApprove(vault, amount);
        IYieldVault(vault).deposit(amount);
        asset.forceApprove(vault, 0); // jangan sisakan allowance
    }

    function _inList(address vault) internal view returns (bool) {
        for (uint256 i; i < vaultList.length; ++i) {
            if (vaultList[i] == vault) return true;
        }
        return false;
    }
}
