// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";

import {TroyRounds} from "../../src/rounds/TroyRounds.sol";
import {ITroyFeed} from "../../src/rounds/ITroyFeed.sol";

interface IPoseidonFeedAdmin {
    function owner() external view returns (address);
    function setPusher(address p, bool ok) external;
    function push(uint32 asset, uint64 mark, uint64 oracle, uint64 bidSz, uint64 askSz) external;
}

/// TroyRounds against the DEPLOYED Troy Oracle (PoseidonFeed) on a fork of Elysium mainnet.
/// Skips (does not fail) when the fork cannot be created. Nothing is broadcast.
/// RPC defaults to the official one; override with ELYSIUM_RPC.
///   forge test --offline --out out-rounds --cache-path cache-rounds --match-path "test/rounds/*" -vv
contract TroyRoundsForkTest is Test {
    ITroyFeed constant FEED = ITroyFeed(0x289eCEa47D1342EF099c1E46a3501b74B488dB22);
    uint32 constant P = 300;
    uint32 constant LAG = 60;
    uint32 constant CUT = 60;

    uint32[5] ASSETS = [uint32(159), 110002, 110052, 110003, 110001];
    string[5] NAMES = ["HYPE", "NVDA", "SP500", "GOLD", "TSLA"];

    bool live;
    TroyRounds rounds;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        string memory rpc = vm.envOr("ELYSIUM_RPC", string("https://rpc.elysium.kinetiq.xyz"));
        try vm.createSelectFork(rpc) returns (uint256) {
            live = block.chainid == 99901 && address(FEED).code.length > 0;
        } catch {
            live = false;
        }
        if (!live) return;
        rounds = new TroyRounds(FEED, owner, treasury, LAG, CUT);
        vm.startPrank(owner);
        for (uint256 i; i < 5; ++i) {
            rounds.addMarket(ASSETS[i], P, 0.1 ether, 5 ether, 50 ether);
        }
        vm.stopPrank();
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
    }

    modifier onlyLive() {
        if (!live) {
            console.log("fork unavailable: skipped");
            vm.skip(true);
        }
        _;
    }

    /// The real feed answers the exact ABI TroyRounds decodes, for every launch market.
    function test_fork_ReadsRealFeed() public onlyLive {
        uint256 printed;
        for (uint256 i; i < 5; ++i) {
            (uint64 mark,,,, uint40 at) = FEED.ticks(ASSETS[i]);
            uint256 age = at == 0 ? type(uint256).max : block.timestamp - at;
            console.log(NAMES[i], mark, at == 0 ? 0 : age);
            if (mark != 0 && at != 0) ++printed;
        }
        console.log("block time", block.timestamp);
        (uint64 hype,,,, uint40 hat) = FEED.ticks(159);
        assertGt(hype, 0, "HYPE has a print");
        assertGt(hat, 0);
        assertGe(printed, 1);
    }

    /// Record a boundary from the real latest HYPE print without touching the feed: if the print
    /// lands inside [B, B + maxLag] of its 5-minute boundary it is taken, otherwise the boundary
    /// is void. Either way the outcome must match the print's own timestamp.
    function test_fork_RecordRealPrint() public onlyLive {
        (uint64 mark,,,, uint40 at) = FEED.ticks(159);
        uint256 b = (uint256(at) / P) * P;
        bool inWindow = at - b <= LAG;
        vm.warp(inWindow ? uint256(at) + 1 : b + LAG + 1);
        rounds.lock(rounds.idOf(0, b));
        TroyRounds.Print memory pr = rounds.boundaryPrint(0, b);
        if (inWindow) {
            assertEq(pr.state, 1);
            assertEq(pr.price, mark);
            assertEq(pr.at, at);
        } else {
            assertEq(pr.state, 2);
        }
        console.log("boundary", b, "print age at boundary", at - b);
        console.log("state", pr.state);
    }

    /// Full round on the real PoseidonFeed contract (its clamps and storage), pushing as an
    /// approved pusher at warped times. Market 0 = HYPE.
    function test_fork_FullRoundOnRealFeed() public onlyLive {
        IPoseidonFeedAdmin admin = IPoseidonFeedAdmin(address(FEED));
        vm.prank(admin.owner());
        admin.setPusher(address(this), true);
        (uint64 mark,,,, uint40 at) = FEED.ticks(159);
        if (block.timestamp < at) vm.warp(at);

        (uint256 id,,,) = rounds.currentRounds(0);
        vm.prank(alice);
        rounds.stake{value: 2 ether}(id, true, address(0));
        vm.prank(bob);
        rounds.stake{value: 3 ether}(id, false, address(0));

        uint256 l = uint64(id);
        vm.warp(l + 12);
        admin.push(159, mark, mark, 0, 0);
        rounds.advance(0);

        vm.warp(l + P + 18);
        uint64 up = mark + mark / 1000; // +0.1%, inside the feed's step bound
        admin.push(159, up, up, 0, 0);
        rounds.advance(0);

        (,,, TroyRounds.Print memory lp, TroyRounds.Print memory cp, TroyRounds.Status s) = rounds.roundInfo(id);
        assertEq(lp.price, mark);
        assertEq(cp.price, up);
        assertEq(uint8(s), uint8(TroyRounds.Status.Up));

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint256 b0 = alice.balance;
        vm.prank(alice);
        rounds.claim(ids);
        assertEq(alice.balance - b0, 4.85 ether); // 5 - 3% rake
        rounds.withdrawRake();
        assertEq(treasury.balance, 0.15 ether);
    }

    /// advanceMany over all five launch markets on real state never reverts.
    function test_fork_AdvanceManyAllMarkets() public onlyLive {
        uint256[] memory ms = new uint256[](5);
        for (uint256 i; i < 5; ++i) ms[i] = i;
        uint256 b = ((block.timestamp + 2 * P) / P) * P;
        vm.warp(b + LAG + 1); // no push since the fork block: every boundary is void
        uint256 done = rounds.advanceMany(ms);
        console.log("boundaries recorded (void: feed not pushed after warp)", done);
        assertEq(done, 5);
    }
}
