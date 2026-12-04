// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FundPoseidonScript} from "../../script/FundPoseidon.s.sol";
import {TroyLiquidity} from "../../src/TroyLiquidity.sol";

interface IMarkFeed2 {
    function markPx(uint32 asset) external view returns (uint64);
}

interface IQuoteFee {
    function quoteFee(PoolKey calldata key, bool sellsBase) external view returns (uint24 fee, int256 gapBps, int256 stormBps);
}

/// Runs the funding script against live Elysium state: $300 from the deployer, +-8% around the mark.
contract FundPoseidonForkTest is Test, FundPoseidonScript {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;

    function setUp() public {
        vm.createSelectFork(vm.envOr("ELY_RPC", string("https://rpc.elysium.kinetiq.xyz")));
        deal(USDC, DEPLOYER, 300e6);
    }

    /// external hop so the prank applies to every call execute() makes
    function executeAs(address o, uint256 a, uint256 b, uint256 c) external returns (FundPoseidonScript.Result memory) {
        return execute(o, a, b, c);
    }

    function test_fundHype() public {
        PoolKey memory pk = poseidonKey();
        uint256 b0 = DEPLOYER.balance;
        vm.startPrank(DEPLOYER, DEPLOYER);
        setBaseFee(500);
        FundPoseidonScript.Result memory r = executeHype(DEPLOYER, 7.6 ether, 300, 200);
        vm.stopPrank();
        (uint24 fee, int256 gap,) = IQuoteFee(POSEIDON).quoteFee(pk, false);
        console.log("HYPE spent", b0 - DEPLOYER.balance);
        console.log("buy fee pips", fee);
        console.logInt(gap);
        console.log("liquidity", r.liquidity);
        console.log("left in wallet wNVDAx / USDC", IERC20(WNVDAX).balanceOf(r.wallet), IERC20(USDC).balanceOf(r.wallet));
        uint256 mark = IMarkFeed2(FEED).markPx(NVDA);
        TroyLiquidity buyer = new TroyLiquidity(IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1), address(this));
        deal(USDC, address(buyer), 20e6);
        uint256 got = buyer.swap(pk, false, 20e6, 0);
        uint256 px = 20e6 * 1e12 * 1e8 / got;
        console.log("$20 buy: mark / paid (1e8)", mark, px);
        vm.prank(DEPLOYER);
        TroyLiquidity(payable(r.wallet)).modify(pk, r.lo, r.hi, -int256(uint256(r.liquidity)));
        console.log("after exit wNVDAx / USDC", IERC20(WNVDAX).balanceOf(r.wallet), IERC20(USDC).balanceOf(r.wallet));
    }

    function test_fund300() public {
        PoolKey memory pk = poseidonKey();
        (, int256 gapBefore,) = IQuoteFee(POSEIDON).quoteFee(pk, true);
        vm.startPrank(DEPLOYER, DEPLOYER);
        setBaseFee(500);
        FundPoseidonScript.Result memory r = execute(DEPLOYER, 300e6, 300, 200);
        vm.stopPrank();
        (, int256 gapAfter,) = IQuoteFee(POSEIDON).quoteFee(pk, true);
        console.log("gap bps before / after");
        console.logInt(gapBefore);
        console.logInt(gapAfter);
        console.log("liquidity", r.liquidity);
        assertGt(r.liquidity, 0);
        assertLt(gapAfter < 0 ? -gapAfter : gapAfter, 30, "pool not at the mark");
        assertEq(TroyLiquidity(payable(r.wallet)).owner(), DEPLOYER);
        // a $100 buy and a $100-sized sell both go through our position
        uint256 bal0 = IERC20(WNVDAX).balanceOf(r.wallet);
        uint256 bal1 = IERC20(USDC).balanceOf(r.wallet);
        console.log("left in wallet wNVDAx / USDC", bal0, bal1);
        // a $20 buy from an outside wallet: effective price vs the mark
        {
            (uint24 feeBuy,,) = IQuoteFee(POSEIDON).quoteFee(pk, false);
            console.log("buy fee pips now", feeBuy);
            uint256 mark = IMarkFeed2(FEED).markPx(NVDA);
            TroyLiquidity buyer = new TroyLiquidity(IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1), address(this));
            deal(USDC, address(buyer), 20e6);
            uint256 got = buyer.swap(pk, false, 20e6, 0);
            uint256 px = 20e6 * 1e12 * 1e8 / got; // USD 1e8 per wNVDAx
            console.log("mark 1e8 / paid 1e8", mark, px);
            console.log("cost vs mark bps", (px - mark) * 10_000 / mark);
        }
        // only the owner can pull liquidity
        vm.expectRevert();
        TroyLiquidity(payable(r.wallet)).modify(pk, r.lo, r.hi, -int256(uint256(r.liquidity)));
        vm.prank(DEPLOYER);
        TroyLiquidity(payable(r.wallet)).modify(pk, r.lo, r.hi, -int256(uint256(r.liquidity)));
        console.log("after full exit wNVDAx / USDC", IERC20(WNVDAX).balanceOf(r.wallet), IERC20(USDC).balanceOf(r.wallet));
    }
}
