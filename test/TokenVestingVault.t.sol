// SPDX-License-Identifier: MIT
pragma solidity 0.8.22;

import "../src/TokenVestingVault.sol";

interface Vm {
    function warp(uint256) external;
    function prank(address) external;
    function expectRevert(bytes4) external;
    function getBlockTimestamp() external view returns (uint256);
}

contract MockToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "allow");
            allowance[from][msg.sender] = allowed - amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockFeeToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) { balanceOf[msg.sender] -= a; balanceOf[to] += a; return true; }
    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += (a - a / 100);
        return true;
    }
}

contract MockVoidUSDT {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function approve(address s, uint256 a) external { allowance[msg.sender][s] = a; }
    function transfer(address to, uint256 a) external { balanceOf[msg.sender] -= a; balanceOf[to] += a; }
    function transferFrom(address f, address to, uint256 a) external {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
    }
}

contract TokenVestingVaultTest {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    MockToken tok;
    TokenVestingVault vault;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address treasury = address(0x7EA5);

    uint64 constant START = 1_700_000_000;
    uint64 constant CLIFF = 30 days;
    uint64 constant DURATION = 360 days;

    function setUp() public {
        vm.warp(START);
        tok = new MockToken();
        vault = new TokenVestingVault(address(tok));
        tok.mint(address(this), 10_000_000e18);
        tok.approve(address(vault), type(uint256).max);
    }

    function testCliffAndLinearRelease() public {
        uint256 id = vault.createSchedule(alice, 360_000e18, START, CLIFF, DURATION, false);

        // Before cliff: 0 releasable
        vm.warp(START + CLIFF - 1);
        require(vault.releasableAmount(id) == 0, "pre-cliff should be 0");
        vm.prank(alice);
        vm.expectRevert(TokenVestingVault.NothingToRelease.selector);
        vault.release(id);

        // At cliff (30/360 = 1/12 = 30,000)
        vm.warp(START + CLIFF);
        require(vault.releasableAmount(id) == 30_000e18, "cliff unlock mismatch");
        vm.prank(alice);
        vault.release(id);
        require(tok.balanceOf(alice) == 30_000e18, "alice cliff bal mismatch");

        // Halfway (180/360 = 180,000 total -> 150,000 more)
        vm.warp(START + 180 days);
        vm.prank(alice);
        vault.release(id);
        require(tok.balanceOf(alice) == 180_000e18, "alice mid bal mismatch");

        // End (full 360,000)
        vm.warp(START + DURATION + 10 days);
        vm.prank(alice);
        vault.release(id);
        require(tok.balanceOf(alice) == 360_000e18, "alice full bal mismatch");
        require(vault.totalLockedObligations() == 0, "obligations not zero");
    }

    function testRevokePreservesVestedTokensForBeneficiary() public {
        uint256 id = vault.createSchedule(alice, 360_000e18, START, CLIFF, DURATION, true);

        // Advance 90 days (25% vested = 90,000) and revoke BEFORE Alice claims
        vm.warp(START + 90 days);
        uint256 ownerBefore = tok.balanceOf(address(this));
        uint256 refunded = vault.revoke(id);
        require(refunded == 270_000e18, "refund mismatch");
        require(tok.balanceOf(address(this)) == ownerBefore + 270_000e18, "owner refund bal mismatch");

        // Even 100 days later, Alice can still claim her exact 90,000 vested and nothing more
        vm.warp(START + 200 days);
        vm.prank(alice);
        uint256 claimed = vault.release(id);
        require(claimed == 90_000e18, "vested protection failed");
        require(vault.totalLockedObligations() == 0, "obligations leaked");
    }

    function testIrrevocableScheduleCannotBeRevoked() public {
        uint256 id = vault.createSchedule(alice, 100_000e18, START, CLIFF, DURATION, false);
        vm.expectRevert(TokenVestingVault.NotRevocable.selector);
        vault.revoke(id);
    }

    function testBatchSchedulesAndReleaseAll() public {
        address[] memory bens = new address[](2);
        bens[0] = alice;
        bens[1] = alice;
        uint256[] memory amts = new uint256[](2);
        amts[0] = 100_000e18;
        amts[1] = 260_000e18;

        vault.createBatchSchedules(bens, amts, START, 0, DURATION, false);
        require(vault.getBeneficiaryScheduleIds(alice).length == 2, "expected 2 schedules");

        vm.warp(START + DURATION / 2);
        vm.prank(alice);
        uint256 got = vault.releaseAllFor(alice);
        require(got == 180_000e18, "batch releaseAll mismatch");
    }

    function testRecoverProtectsLockedTokensAllowsExcess() public {
        vault.createSchedule(alice, 100_000e18, START, 0, DURATION, false);

        // Cannot recover locked obligations
        vm.expectRevert(TokenVestingVault.CannotRecoverProtectedToken.selector);
        vault.recoverERC20(address(tok), treasury, 1);

        // Stray excess sent directly to vault CAN be recovered safely
        tok.transfer(address(vault), 500e18);
        vault.recoverERC20(address(tok), treasury, 500e18);
        require(tok.balanceOf(treasury) == 500e18, "excess recovery failed");

        // Still cannot recover 1 wei of Alice's locked 100k
        vm.expectRevert(TokenVestingVault.CannotRecoverProtectedToken.selector);
        vault.recoverERC20(address(tok), treasury, 1);
    }

    function testVoidReturnUSDTCompatibility() public {
        MockVoidUSDT usdt = new MockVoidUSDT();
        TokenVestingVault uVault = new TokenVestingVault(address(usdt));
        usdt.mint(address(this), 100_000e6);
        usdt.approve(address(uVault), type(uint256).max);

        uint256 id = uVault.createSchedule(alice, 100_000e6, START, 0, 100 days, false);
        vm.warp(START + 100 days);
        vm.prank(alice);
        uVault.release(id);
        require(usdt.balanceOf(alice) == 100_000e6, "void USDT failed");
    }

    function testFeeOnTransferReverts() public {
        MockFeeToken feeTok = new MockFeeToken();
        TokenVestingVault fVault = new TokenVestingVault(address(feeTok));
        feeTok.mint(address(this), 100_000e18);
        feeTok.approve(address(fVault), type(uint256).max);

        vm.expectRevert(TokenVestingVault.FeeOnTransferNotSupported.selector);
        fVault.createSchedule(alice, 100_000e18, START, 0, 100 days, false);
    }

    function testTwoStepOwnershipAndUnauthorizedReverts() public {
        vm.prank(alice);
        vm.expectRevert(TokenVestingVault.Unauthorized.selector);
        vault.createSchedule(bob, 100e18, START, 0, 100 days, false);

        vault.transferOwnership(alice);
        vm.prank(bob);
        vm.expectRevert(TokenVestingVault.Unauthorized.selector);
        vault.acceptOwnership();

        vm.prank(alice);
        vault.acceptOwnership();
        require(vault.owner() == alice, "owner not transferred");
    }

    function testFuzz_SolvencyAndExactConservation(uint96 amountRaw, uint32 cliffRaw, uint32 durRaw, uint32 revokeDt) public {
        uint256 amount = (uint256(amountRaw) % 1_000_000e18) + 1e18;
        uint64 dur = uint64((uint256(durRaw) % 730 days) + 1 days);
        uint64 cliff = uint64(uint256(cliffRaw) % (uint256(dur) + 1));
        uint64 revTime = START + uint64(uint256(revokeDt) % (uint256(dur) + 30 days));

        uint256 id = vault.createSchedule(alice, amount, START, cliff, dur, true);

        vm.warp(revTime);
        uint256 refunded = vault.revoke(id);

        uint256 claimable = vault.releasableAmount(id);
        uint256 claimed = 0;
        if (claimable > 0) {
            vm.prank(alice);
            claimed = vault.release(id);
        }

        require(refunded + claimed == amount, "conservation violated");
        require(vault.totalLockedObligations() == 0, "residual obligation");
        require(tok.balanceOf(address(vault)) == 0, "stuck tokens");
    }
}