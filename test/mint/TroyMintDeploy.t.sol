// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TroyMintHook, IMintFeed} from "../../src/mint/TroyMintHook.sol";
import {TroyMintFactory} from "../../src/mint/TroyMintFactory.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintPool, MintPoolTerms} from "../../src/mint/TroyMintPool.sol";
import {TroyMintRouter} from "../../src/mint/TroyMintRouter.sol";
import {DeployTroyMintLive} from "../../script/mint/DeployTroyMintLive.s.sol";
import {MintKit, MintFeed} from "./MintKit.sol";

/// The engine deployed the way it is on chain: a real CREATE2 of the hook's whole creation
/// code at a mined address, and the launch script run end to end against local stand-ins.
contract TroyMintDeployTest is MintKit {
    using PoolIdLibrary for PoolKey;

    uint160 constant FLAG_MASK = (1 << 14) - 1;

    function setUp() public {
        _engine();
    }

    /// The hook's creation code carries the factory's, which carries the token's, the pool's
    /// and the vault's. All of it has to fit the chain's limits: 49,152 bytes of creation code
    /// and 24,576 bytes of runtime code per contract.
    function test_hook_and_factory_deploy_within_the_size_limits() public {
        bytes memory init = abi.encodePacked(type(TroyMintHook).creationCode, abi.encode(manager, feed, troy, treasury));
        assertLe(init.length, 49_152);
        bytes32 initHash = keccak256(init);
        bytes32 salt;
        for (uint256 s;; s++) {
            address a = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xFF), address(this), s, initHash)))));
            if (uint160(a) & FLAG_MASK == FLAGS) {
                salt = bytes32(s);
                break;
            }
        }
        TroyMintHook h = new TroyMintHook{salt: salt}(manager, IMintFeed(address(feed)), troy, treasury);
        TroyMintFactory f = h.factory();
        assertEq(uint160(address(h)) & FLAG_MASK, FLAGS);
        assertEq(f.hook(), address(h));
        assertLe(address(h).code.length, 24_576);
        assertLe(address(f).code.length, 24_576);
        assertGt(address(f).code.length, 0);

        vm.startPrank(troy);
        h.setQuote(address(usdc), true);
        h.setAsset(NVDA, true);
        (, address t, address p) = h.createPoolMarket(_listing("eNVDA"), _terms());
        (, address t2, address v) = h.createVaultMarket(_listing("eTSLA"));
        vm.stopPrank();
        assertLe(p.code.length, 24_576);
        assertEq(address(TroyMintPool(p).pm()), address(manager));
        assertEq(address(TroyMintPool(p).feed()), address(feed));
        assertEq(TroyMintToken(t).minter(), address(h));
        assertEq(h.vaultOf(t2), v);
    }

    /// The launch script, run as the owner against a PoolManager, an oracle and a USDC placed
    /// at the addresses it names: afterwards the market trades and only the owner can add one.
    function test_launch_script_end_to_end() public {
        DeployTroyMintLive d = new DeployTroyMintLive();
        address pm = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
        address oracle = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
        address quote = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
        deployCodeTo("PoolManager.sol:PoolManager", abi.encode(address(this)), pm);
        vm.etch(oracle, address(feed).code);
        MintFeed(oracle).set(NVDA, PX);
        vm.etch(quote, address(usdc).code);

        address owner_ = address(this); // the script's sender
        (TroyMintHook h, address token, address pool, PoolKey memory k) = d.run();

        assertEq(uint160(address(h)) & FLAG_MASK, FLAGS);
        assertEq(h.owner(), owner_);
        assertEq(h.treasury(), owner_);
        assertEq(address(h.poolManager()), pm);
        assertEq(address(h.feed()), oracle);
        assertTrue(h.quotes(quote) && h.assets(NVDA));
        assertFalse(h.creators(owner_));
        TroyMintHook.Market memory m = h.market(k.toId());
        assertTrue(m.set && m.pooled);
        assertEq(m.vault, pool);
        assertEq(m.maxSwapQuote, 100e6);
        assertEq(m.maxBlockQuote, 250e6);
        assertEq(m.maxSupply, uint256(500e18) * 1e8 / PX); // $500 of eNVDA at the mark
        TroyMintPool lp = TroyMintPool(pool);
        assertEq(address(lp.pm()), pm);
        assertEq(address(lp.feed()), oracle);
        assertEq(lp.quote(), quote);
        assertEq(lp.token(), token);
        assertEq(lp.issuer(), owner_);
        assertEq(lp.minCoverageBps(), 11_000);
        assertEq(lp.delay(), 15 minutes);
        assertEq(lp.feeBps(), 20);
        assertEq(TroyMintToken(token).symbol(), "eNVDA");

        // nobody else creates a market on it
        vm.prank(makeAddr("somebody"));
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        h.createPoolMarket(TroyMintHook.Listing("x", "x", NVDA, quote, 20, 80, 0, 0, 1), _terms());

        // the proof run: fund the pool, wait, claim, buy, sell, sweep
        address user = makeAddr("user");
        MockERC20(quote).mint(user, 25e6);
        TroyMintRouter r = new TroyMintRouter(lp.pm());
        vm.startPrank(user);
        IERC20(quote).approve(pool, 20e6);
        lp.requestDeposit(20e6);
        vm.warp(block.timestamp + 15 minutes);
        MintFeed(oracle).set(NVDA, PX);
        lp.claimDeposit(user);
        IERC20(quote).approve(address(r), 5e6);
        bool tokenIs0 = token < quote;
        uint256 got = r.swapExactIn(k, !tokenIs0, 5e6, 1, user);
        IERC20(token).approve(address(r), got);
        uint256 back = r.swapExactIn(k, tokenIs0, got, 1, user);
        vm.stopPrank();
        h.sweep(token);
        assertGt(back, 4.97e6);
        assertLt(back, 5e6);
        assertEq(IERC20(token).totalSupply(), 0);
        assertGt(lp.nav(), 20e6);
    }
}
