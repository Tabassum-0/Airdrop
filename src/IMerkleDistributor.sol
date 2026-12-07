// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

interface IMerkleDistributor {
    event Claimed(uint256 indexed index, address indexed account, uint256 amount);
    event Swept(address indexed to, uint256 amount);

    error AlreadyClaimed();
    error InvalidProof();
    error ClaimWindowClosed();
    error ClaimWindowStillOpen();
    error ZeroAddress();
    error ZeroRoot();

    function token() external view returns (address);
    function merkleRoot() external view returns (bytes32);
    function endTime() external view returns (uint64);
    function isClaimed(uint256 index) external view returns (bool);
    function claim(uint256 index, address account, uint256 amount, bytes32[] calldata proof) external;
}
