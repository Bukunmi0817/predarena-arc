// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/PredArena.sol";
import "../src/MockUSDC.sol";

contract PredArenaTest is Test {
    PredArena arena;
    MockUSDC  usdc;

    address treasury = address(0xBEEF);
    address player1  = address(0x1);
    address player2  = address(0x2);

    uint256 constant BTC_START = 6_500_000_000_000; // $65,000 @ 8 decimal places
    uint256 constant ETH_START =   320_000_000_000; // $3,200  @ 8 decimal places

    function setUp() public {
        // Deploy fresh contracts before every test
        usdc  = new MockUSDC();
        arena = new PredArena(address(usdc), treasury);

        // Give each player 1000 USDC
        usdc.mint(player1, 1_000e6);
        usdc.mint(player2, 1_000e6);

        // Players approve the arena contract to spend their USDC
        vm.prank(player1); usdc.approve(address(arena), type(uint256).max);
        vm.prank(player2); usdc.approve(address(arena), type(uint256).max);
    }

    // Helper — creates a standard 1h BTC vs ETH battle
    function _createBattle() internal returns (uint256) {
        return arena.createBattle(
            "BTC", "ETH", "Major", "1h",
            block.timestamp,
            block.timestamp + 3600,
            BTC_START,
            ETH_START
        );
    }

    // ── Test 1: Battle creation ───────────────────────────────────────────────────

    function test_CreateBattle() public {
        uint256 id = _createBattle();
        PredArena.Battle memory b = arena.getBattle(id);
        assertEq(b.coinA, "BTC");
        assertEq(b.coinB, "ETH");
        assertEq(uint(b.status), uint(PredArena.Status.Live));
    }

    // ── Test 2: Placing a bet ─────────────────────────────────────────────────────

    function test_PlaceBet() public {
        uint256 battleId = _createBattle();

        vm.prank(player1);
        uint256 tid = arena.placeBet(battleId, PredArena.Side.CoinA, 100e6, 17_600);

        PredArena.Ticket memory t = arena.getTicket(tid);
        assertEq(t.player, player1);
        assertEq(t.stake,  100e6);
        assertEq(arena.getBattle(battleId).poolA, 100e6);
    }

    // ── Test 3: Cannot bet after battle ends ──────────────────────────────────────

    function test_PlaceBet_Reverts_AfterEnd() public {
        uint256 battleId = _createBattle();
        vm.warp(block.timestamp + 3601); // fast-forward past end time
        vm.prank(player1);
        vm.expectRevert("Battle ended");
        arena.placeBet(battleId, PredArena.Side.CoinA, 100e6, 17_600);
    }

    // ── Test 4: CoinA wins settlement ─────────────────────────────────────────────

    function test_Settle_CoinAWins() public {
        uint256 battleId = _createBattle();

        vm.prank(player1); arena.placeBet(battleId, PredArena.Side.CoinA, 100e6, 17_600);
        vm.prank(player2); arena.placeBet(battleId, PredArena.Side.CoinB, 100e6, 19_400);

        vm.warp(block.timestamp + 3601);

        // BTC +2%, ETH +0.5% — BTC wins
        arena.settleBattle(battleId, 6_630_000_000_000, 321_600_000_000);

        assertEq(uint(arena.getBattle(battleId).winner), uint(PredArena.Side.CoinA));
        assertGt(arena.getBalance(player1), 0); // winner has balance
        assertEq(arena.getBalance(player2), 0); // loser has nothing
    }

    // ── Test 5: Draw settlement ───────────────────────────────────────────────────

    function test_Settle_Draw() public {
        uint256 battleId = _createBattle();

        vm.prank(player1); arena.placeBet(battleId, PredArena.Side.Draw, 100e6, 34_000);

        vm.warp(block.timestamp + 3601);

        // Both +1.0% — within 0.1% draw threshold
        arena.settleBattle(battleId, 6_565_000_000_000, 323_200_000_000);

        assertEq(uint(arena.getBattle(battleId).winner), uint(PredArena.Side.Draw));
        assertGt(arena.getBalance(player1), 0);
    }

    // ── Test 6: Platform fee goes to treasury ─────────────────────────────────────

    function test_PlatformFee() public {
        uint256 battleId = _createBattle();

        vm.prank(player1); arena.placeBet(battleId, PredArena.Side.CoinA, 100e6, 17_600);
        vm.prank(player2); arena.placeBet(battleId, PredArena.Side.CoinB, 100e6, 19_400);

        vm.warp(block.timestamp + 3601);
        arena.settleBattle(battleId, 6_630_000_000_000, 321_600_000_000);

        // 5% of 200 USDC total pot = 10 USDC to treasury
        assertEq(arena.getBalance(treasury), 10e6);
    }

    // ── Test 7: Withdrawal with 1% fee ────────────────────────────────────────────

    function test_Withdraw() public {
        uint256 battleId = _createBattle();

        vm.prank(player1); arena.placeBet(battleId, PredArena.Side.CoinA, 100e6, 17_600);
        vm.prank(player2); arena.placeBet(battleId, PredArena.Side.CoinB, 100e6, 19_400);

        vm.warp(block.timestamp + 3601);
        arena.settleBattle(battleId, 6_630_000_000_000, 321_600_000_000);

        uint256 winnings = arena.getBalance(player1);
        uint256 before   = usdc.balanceOf(player1);

        vm.prank(player1);
        arena.withdraw(winnings);

        uint256 received = usdc.balanceOf(player1) - before;
        uint256 expected = winnings - (winnings * 100 / 10_000); // minus 1% fee
        assertEq(received, expected);
    }

    // ── Test 8: Cancel battle refunds all stakers ─────────────────────────────────

    function test_CancelBattle_Refunds() public {
        uint256 battleId = _createBattle();

        vm.prank(player1); arena.placeBet(battleId, PredArena.Side.CoinA, 100e6, 17_600);

        arena.cancelBattle(battleId);

        assertEq(arena.getBalance(player1), 100e6);
        assertEq(uint(arena.getBattle(battleId).status), uint(PredArena.Status.Cancelled));
    }

    // ── Test 9: Full parlay — both legs win ───────────────────────────────────────

    function test_Combo_AllLegsWin() public {
        uint256 b1 = _createBattle();
        uint256 b2 = arena.createBattle(
            "SOL", "AVAX", "L1", "4h",
            block.timestamp, block.timestamp + 3600,
            15_000_000_000,  // SOL $150
            2_500_000_000    // AVAX $25
        );

        uint256[]          memory bids  = new uint256[](2);
        PredArena.Side[]   memory sides = new PredArena.Side[](2);
        uint256[]          memory odds  = new uint256[](2);

        bids[0] = b1;   bids[1] = b2;
        sides[0] = PredArena.Side.CoinA; sides[1] = PredArena.Side.CoinA;
        odds[0]  = 17_600; odds[1] = 16_800;

        // comboOdds = (17600 * 16800) / 10000 = 29568
        uint256 comboOdds = (17_600 * 16_800) / 10_000;

        vm.prank(player1);
        arena.placeCombo(bids, sides, odds, 100e6, comboOdds);

        vm.warp(block.timestamp + 3601);

        // BTC wins leg 1, SOL wins leg 2
        arena.settleBattle(b1, 6_630_000_000_000, 321_600_000_000);
        arena.settleBattle(b2, 15_300_000_000, 2_505_000_000);

        arena.settleCombo(1);

        assertGt(arena.getBalance(player1), 0);
    }
}
