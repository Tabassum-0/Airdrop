// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IMerkleDistributor} from "./IMerkleDistributor.sol";

/// @title MerkleDistributor
/// @author Tabassum
/// @notice Distributes an ERC20 to an arbitrarily large recipient set while storing only a
///         single 32-byte Merkle root on-chain. Claim status is tracked in a packed bitmap
///         (1 bit per recipient, 256 recipients per storage slot).
///
/// Leaf format (compatible with the OpenZeppelin JS merkle-tree package, StandardMerkleTree):
///     leaf = keccak256(bytes.concat(keccak256(abi.encode(index, account, amount))))
/// The double hash prevents second-preimage attacks where an internal node is passed off
/// as a leaf. Pairs are hashed in sorted order, so proofs carry no left/right flags.
///
/// Design notes:
///  - `claim` is permissionless to call (relayers / airdrop UIs can pay gas) but tokens
///    always go to `account`, so a relayer can never redirect funds.
///  - After `endTime`, claims close and the owner can sweep leftovers (set endTime = 0
///    to disable the window and the sweep entirely, i.e. claims never expire).
///  - The contract must be funded with the full allocation total after deployment.
///  - Not suitable for fee-on-transfer / rebasing tokens: amounts are fixed in the tree.
contract MerkleDistributor is IMerkleDistributor, Ownable {
    using SafeERC20 for IERC20;

    IERC20 private immutable _token;
    bytes32 public immutable merkleRoot;
    uint64 public immutable endTime;

    /// @dev word index => 256-bit claimed bitmap
    mapping(uint256 => uint256) private _claimedBitMap;

    /// @param token_ ERC20 being distributed.
    /// @param merkleRoot_ Root of the allocation tree.
    /// @param endTime_ Unix timestamp after which claims close (0 = never).
    /// @param owner_ Address allowed to sweep unclaimed tokens after `endTime`.
    constructor(address token_, bytes32 merkleRoot_, uint64 endTime_, address owner_) Ownable(owner_) {
        if (token_ == address(0)) revert ZeroAddress();
        if (merkleRoot_ == bytes32(0)) revert ZeroRoot();
        _token = IERC20(token_);
        merkleRoot = merkleRoot_;
        endTime = endTime_;
    }

    /// @inheritdoc IMerkleDistributor
    function token() external view override returns (address) {
        return address(_token);
    }

    /// @inheritdoc IMerkleDistributor
    function isClaimed(uint256 index) public view override returns (bool) {
        uint256 word = _claimedBitMap[index >> 8];
        return word & (1 << (index & 0xff)) != 0;
    }

    /// @inheritdoc IMerkleDistributor
    function claim(uint256 index, address account, uint256 amount, bytes32[] calldata proof) external override {
        if (endTime != 0 && block.timestamp > endTime) revert ClaimWindowClosed();
        if (isClaimed(index)) revert AlreadyClaimed();

        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(index, account, amount))));
        if (!MerkleProof.verifyCalldata(proof, merkleRoot, leaf)) revert InvalidProof();

        // Effects before interaction (checks-effects-interactions).
        _claimedBitMap[index >> 8] |= (1 << (index & 0xff));

        _token.safeTransfer(account, amount);
        emit Claimed(index, account, amount);
    }

    /// @notice Recover whatever was never claimed once the claim window has closed.
    function sweep(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (endTime == 0 || block.timestamp <= endTime) revert ClaimWindowStillOpen();
        uint256 balance = _token.balanceOf(address(this));
        _token.safeTransfer(to, balance);
        emit Swept(to, balance);
    }
}
