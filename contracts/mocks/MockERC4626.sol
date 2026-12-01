// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

/// @notice TESTNET/TEST ONLY. Plain OpenZeppelin ERC-4626; "yield" = tokens sent straight to the vault.
contract MockERC4626 is ERC4626 {
    constructor(IERC20 asset_) ERC20("Mock 4626 Vault", "m4626") ERC4626(asset_) {}
}
