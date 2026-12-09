// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MerkleDistributor} from "../src/MerkleDistributor.sol";

/// forge script script/Deploy.s.sol --rpc-url $RPC --broadcast --verify
///
/// Env:
///   TOKEN      ERC20 to distribute
///   TREE_JSON  path to generate-merkle.js output (default: test/fixtures/tree.json)
///   END_TIME   unix ts when claims close (0 = never)
///   OWNER      address allowed to sweep leftovers (default: deployer)
///   FUND       "true" to transfer `total` from the deployer to the distributor after deploy
contract Deploy is Script {
    function run() external returns (MerkleDistributor d) {
        address token = vm.envAddress("TOKEN");
        string memory path = vm.envOr("TREE_JSON", string("test/fixtures/tree.json"));
        uint64 endTime = uint64(vm.envOr("END_TIME", uint256(0)));

        string memory json = vm.readFile(path);
        bytes32 root = vm.parseJsonBytes32(json, ".merkleRoot");
        uint256 total = vm.parseJsonUint(json, ".total");

        vm.startBroadcast();
        address owner = vm.envOr("OWNER", msg.sender);
        d = new MerkleDistributor(token, root, endTime, owner);
        if (vm.envOr("FUND", false)) IERC20(token).transfer(address(d), total);
        vm.stopBroadcast();

        console.log("MerkleDistributor:", address(d));
        console.log("root:", vm.toString(root));
        console.log("total to fund:", total);
    }
}
