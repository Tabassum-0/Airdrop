// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MerkleDistributor} from "../src/MerkleDistributor.sol";
import {IMerkleDistributor} from "../src/IMerkleDistributor.sol";

contract MockToken is ERC20 {
    constructor() ERC20("Mock", "MOCK") {}

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }
}

/// @dev Minimal in-Solidity tree builder (sorted-pair, double-hashed leaves) so fuzz tests
///      can generate trees of any size. Odd nodes are promoted unchanged to the next level.
library TreeLib {
    function leaf(uint256 index, address account, uint256 amount) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account, amount))));
    }

    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        uint256 n = leaves.length;
        bytes32[] memory layer = leaves;
        while (n > 1) {
            uint256 next = (n + 1) / 2;
            bytes32[] memory up = new bytes32[](next);
            for (uint256 i = 0; i < n / 2; i++) up[i] = hashPair(layer[2 * i], layer[2 * i + 1]);
            if (n % 2 == 1) up[next - 1] = layer[n - 1];
            layer = up;
            n = next;
        }
        return layer[0];
    }

    function proof(bytes32[] memory leaves, uint256 idx) internal pure returns (bytes32[] memory out) {
        uint256 n = leaves.length;
        bytes32[] memory tmp = new bytes32[](256);
        uint256 len;
        bytes32[] memory layer = leaves;
        while (n > 1) {
            uint256 sib = idx ^ 1;
            if (sib < n) tmp[len++] = layer[sib];
            uint256 next = (n + 1) / 2;
            bytes32[] memory up = new bytes32[](next);
            for (uint256 i = 0; i < n / 2; i++) up[i] = hashPair(layer[2 * i], layer[2 * i + 1]);
            if (n % 2 == 1) up[next - 1] = layer[n - 1];
            layer = up;
            idx >>= 1;
            n = next;
        }
        out = new bytes32[](len);
        for (uint256 i = 0; i < len; i++) out[i] = tmp[i];
    }
}

contract MerkleDistributorTest is Test {
    MockToken token;
    address owner = makeAddr("owner");
    address relayer = makeAddr("relayer");

    function _deploy(uint256 n, uint64 end)
        internal
        returns (MerkleDistributor d, address[] memory accts, uint256[] memory amts, bytes32[] memory leaves)
    {
        accts = new address[](n);
        amts = new uint256[](n);
        leaves = new bytes32[](n);
        uint256 total;
        for (uint256 i; i < n; i++) {
            accts[i] = address(uint160(0x1000 + i));
            amts[i] = (i + 1) * 1e18;
            total += amts[i];
            leaves[i] = TreeLib.leaf(i, accts[i], amts[i]);
        }
        token = new MockToken();
        d = new MerkleDistributor(address(token), TreeLib.root(leaves), end, owner);
        token.mint(address(d), total);
    }

    // ───────────── happy path ─────────────

    function test_claim_paysAccount_andMarksClaimed() public {
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(10, 0);
        bytes32[] memory p = TreeLib.proof(l, 3);

        vm.expectEmit(true, true, false, true);
        emit IMerkleDistributor.Claimed(3, a[3], m[3]);
        vm.prank(relayer); // a third party pays gas; funds still go to the account
        d.claim(3, a[3], m[3], p);

        assertEq(token.balanceOf(a[3]), m[3]);
        assertEq(token.balanceOf(relayer), 0);
        assertTrue(d.isClaimed(3));
        assertFalse(d.isClaimed(2));
    }

    function test_everyLeaf_oddAndEvenSizes() public {
        for (uint256 n = 1; n <= 33; n++) {
            (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(n, 0);
            for (uint256 i; i < n; i++) {
                d.claim(i, a[i], m[i], TreeLib.proof(l, i));
                assertEq(token.balanceOf(a[i]), m[i]);
            }
            assertEq(token.balanceOf(address(d)), 0);
        }
    }

    // ───────────── rejection paths ─────────────

    function test_revert_doubleClaim() public {
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(4, 0);
        bytes32[] memory p = TreeLib.proof(l, 1);
        d.claim(1, a[1], m[1], p);
        vm.expectRevert(IMerkleDistributor.AlreadyClaimed.selector);
        d.claim(1, a[1], m[1], p);
    }

    function test_revert_wrongAmount() public {
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(4, 0);
        vm.expectRevert(IMerkleDistributor.InvalidProof.selector);
        d.claim(1, a[1], m[1] + 1, TreeLib.proof(l, 1));
    }

    function test_revert_wrongAccount_cannotRedirect() public {
        (MerkleDistributor d,, uint256[] memory m, bytes32[] memory l) = _deploy(4, 0);
        vm.expectRevert(IMerkleDistributor.InvalidProof.selector);
        d.claim(1, relayer, m[1], TreeLib.proof(l, 1));
    }

    function test_revert_wrongIndex_noBitmapGriefing() public {
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(4, 0);
        vm.expectRevert(IMerkleDistributor.InvalidProof.selector);
        d.claim(2, a[1], m[1], TreeLib.proof(l, 1));
        // victim's real claim is untouched
        d.claim(1, a[1], m[1], TreeLib.proof(l, 1));
    }

    function test_revert_internalNodeAsLeaf_secondPreimage() public {
        (MerkleDistributor d,,, bytes32[] memory l) = _deploy(4, 0);
        // Attacker tries to present hash(l0,l1) (an internal node) as if it were a leaf preimage.
        bytes32 inner = TreeLib.hashPair(l[0], l[1]);
        bytes32[] memory p = new bytes32[](1);
        p[0] = TreeLib.hashPair(l[2], l[3]);
        // abi.encode(index, account, amount) is 96 bytes, so a 64-byte node preimage cannot match.
        vm.expectRevert(IMerkleDistributor.InvalidProof.selector);
        d.claim(uint256(inner), address(uint160(uint256(inner))), 1, p);
    }

    function test_revert_emptyProof_multiLeaf() public {
        (MerkleDistributor d, address[] memory a, uint256[] memory m,) = _deploy(4, 0);
        vm.expectRevert(IMerkleDistributor.InvalidProof.selector);
        d.claim(0, a[0], m[0], new bytes32[](0));
    }

    // ───────────── claim window + sweep ─────────────

    function test_claimWindow_closes_andSweepWorks() public {
        uint64 end = uint64(block.timestamp + 7 days);
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(5, end);

        d.claim(0, a[0], m[0], TreeLib.proof(l, 0)); // inside window
        vm.warp(end); // boundary: still claimable at exactly endTime
        d.claim(1, a[1], m[1], TreeLib.proof(l, 1));

        vm.prank(owner);
        vm.expectRevert(IMerkleDistributor.ClaimWindowStillOpen.selector);
        d.sweep(owner);

        vm.warp(end + 1);
        vm.expectRevert(IMerkleDistributor.ClaimWindowClosed.selector);
        d.claim(2, a[2], m[2], TreeLib.proof(l, 2));

        uint256 left = token.balanceOf(address(d));
        vm.prank(owner);
        d.sweep(owner);
        assertEq(token.balanceOf(owner), left);
        assertEq(token.balanceOf(address(d)), 0);
    }

    function test_sweep_onlyOwner() public {
        (MerkleDistributor d,,,) = _deploy(2, uint64(block.timestamp + 1));
        vm.warp(block.timestamp + 2);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, relayer));
        d.sweep(relayer);
    }

    function test_sweep_disabled_whenNoEndTime() public {
        (MerkleDistributor d,,,) = _deploy(2, 0);
        vm.warp(block.timestamp + 365 days * 10);
        vm.prank(owner);
        vm.expectRevert(IMerkleDistributor.ClaimWindowStillOpen.selector);
        d.sweep(owner);
    }

    function test_constructor_validation() public {
        MockToken t = new MockToken();
        vm.expectRevert(IMerkleDistributor.ZeroAddress.selector);
        new MerkleDistributor(address(0), bytes32(uint256(1)), 0, owner);
        vm.expectRevert(IMerkleDistributor.ZeroRoot.selector);
        new MerkleDistributor(address(t), bytes32(0), 0, owner);
    }

    // ───────────── bitmap boundaries ─────────────

    function test_bitmap_wordBoundaries() public {
        // 600 leaves spans 3 bitmap words; claim around the 255/256 and 511/512 edges.
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(600, 0);
        uint256[6] memory idxs = [uint256(255), 256, 257, 511, 512, 599];
        for (uint256 k; k < idxs.length; k++) {
            uint256 i = idxs[k];
            d.claim(i, a[i], m[i], TreeLib.proof(l, i));
            assertTrue(d.isClaimed(i));
        }
        assertFalse(d.isClaimed(254));
        assertFalse(d.isClaimed(258));
        assertFalse(d.isClaimed(510));
        assertFalse(d.isClaimed(513));
    }

    // ───────────── fuzz ─────────────

    function testFuzz_randomLeaf(uint8 sizeSeed, uint256 pick) public {
        uint256 n = bound(sizeSeed, 1, 200);
        pick = bound(pick, 0, n - 1);
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(n, 0);
        d.claim(pick, a[pick], m[pick], TreeLib.proof(l, pick));
        assertEq(token.balanceOf(a[pick]), m[pick]);
        assertTrue(d.isClaimed(pick));
    }

    function testFuzz_forgedClaimNeverPasses(uint256 index, address who, uint256 amount) public {
        (MerkleDistributor d, address[] memory a, uint256[] memory m, bytes32[] memory l) = _deploy(8, 0);
        vm.assume(!(index < 8 && who == a[index] && amount == m[index]));
        vm.expectRevert(IMerkleDistributor.InvalidProof.selector);
        d.claim(index, who, amount, TreeLib.proof(l, index % 8));
    }

    // ───────────── cross-check: JS-generated tree (OpenZeppelin StandardMerkleTree) ─────────────

    function test_offchainTree_compatibility() public {
        string memory json = vm.readFile("test/fixtures/tree.json");
        bytes32 root = vm.parseJsonBytes32(json, ".merkleRoot");
        uint256 total = vm.parseJsonUint(json, ".total");
        uint256 count = vm.parseJsonUint(json, ".count");

        token = new MockToken();
        MerkleDistributor d = new MerkleDistributor(address(token), root, 0, owner);
        token.mint(address(d), total);

        for (uint256 i; i < count; i++) {
            string memory k = string.concat(".claims[", vm.toString(i), "]");
            address acct = vm.parseJsonAddress(json, string.concat(k, ".account"));
            uint256 amt = vm.parseJsonUint(json, string.concat(k, ".amount"));
            bytes32[] memory proof = vm.parseJsonBytes32Array(json, string.concat(k, ".proof"));
            d.claim(i, acct, amt, proof);
            assertEq(token.balanceOf(acct), amt);
        }
        assertEq(token.balanceOf(address(d)), 0);
    }
}
