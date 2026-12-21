// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {L1YbbERC20Gateway} from "contracts/tokenbridge/ethereum/gateway/L1YbbERC20Gateway.sol";
import {L1GatewayRouter} from "contracts/tokenbridge/ethereum/gateway/L1GatewayRouter.sol";
import {MasterVault} from "contracts/tokenbridge/libraries/vault/MasterVault.sol";
import {MasterVaultFactory} from "contracts/tokenbridge/libraries/vault/MasterVaultFactory.sol";
import {MasterVaultRoles} from "contracts/tokenbridge/libraries/vault/MasterVaultRoles.sol";
import {
    BeaconProxyFactory,
    ClonableBeaconProxy
} from "contracts/tokenbridge/libraries/ClonableBeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IGatewayRouter} from "contracts/tokenbridge/libraries/gateway/IGatewayRouter.sol";
import {ITokenGateway} from "contracts/tokenbridge/libraries/gateway/ITokenGateway.sol";
import {TestERC20} from "contracts/tokenbridge/test/TestERC20.sol";
import {InboxMock} from "contracts/tokenbridge/test/InboxMock.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    GatewayMessageHandler
} from "contracts/tokenbridge/libraries/gateway/GatewayMessageHandler.sol";

contract L1YbbERC20GatewayTest is Test {
    L1YbbERC20Gateway public gateway;
    L1GatewayRouter public router;
    MasterVaultFactory public factory;
    TestERC20 public token;
    InboxMock public inbox;

    address public l2Gateway = makeAddr("l2Gateway");
    address public l2Router = makeAddr("l2Router");
    address public l2BeaconProxyFactory = makeAddr("l2BeaconProxyFactory");
    address public user = makeAddr("user");
    address public l2Dest = makeAddr("l2Dest");

    uint256 public constant DEPOSIT_AMOUNT = 1000e18;
    uint256 public maxSubmissionCost = 0;
    uint256 public maxGas = 1_000_000;
    uint256 public gasPriceBid = 1;

    function setUp() public {
        inbox = new InboxMock();
        router = new L1GatewayRouter();

        MasterVault masterVaultImpl = new MasterVault();

        factory = new MasterVaultFactory();

        gateway = new L1YbbERC20Gateway();
        gateway.initialize(
            l2Gateway,
            address(router),
            address(inbox),
            keccak256(type(ClonableBeaconProxy).creationCode),
            l2BeaconProxyFactory,
            address(factory),
            address(this)
        );

        router.initialize(
            address(this), // owner
            address(gateway), // default gateway
            address(0), // whitelist (unused)
            l2Router, // counterpart
            address(inbox)
        );

        factory.initialize(address(masterVaultImpl), address(this), IGatewayRouter(address(router)));

        token = new TestERC20();
        vm.prank(user);
        token.mintAmount(DEPOSIT_AMOUNT);
    }

    function test_outboundTransfer_depositsToVault() public {
        uint256 userBalanceBefore = token.balanceOf(user);
        assertEq(userBalanceBefore, DEPOSIT_AMOUNT, "User should have tokens");

        vm.prank(user);
        token.approve(address(gateway), DEPOSIT_AMOUNT);

        bytes memory userData = abi.encode(maxSubmissionCost, "");

        // needed ETH to cover the retryable ticket: maxSubmissionCost + maxGas * gasPriceBid
        uint256 retryableCost = maxSubmissionCost + maxGas * gasPriceBid;
        vm.deal(user, retryableCost);

        vm.prank(user);
        router.outboundTransferCustomRefund{value: retryableCost}(
            address(token), user, l2Dest, DEPOSIT_AMOUNT, maxGas, gasPriceBid, userData
        );

        assertEq(token.balanceOf(user), 0, "User should have no tokens left");

        // verify MasterVault was deployed and holds the tokens
        address vaultAddr = factory.calculateVaultAddress(address(token));
        assertTrue(vaultAddr.code.length > 0, "Vault should be deployed");
        assertEq(token.balanceOf(vaultAddr), DEPOSIT_AMOUNT, "Vault should hold deposited tokens");

        // verify gateway holds vault shares (1:1 ratio when solvent)
        uint256 expectedShares = DEPOSIT_AMOUNT;
        MasterVault vault = MasterVault(vaultAddr);
        assertEq(
            vault.balanceOf(address(gateway)), expectedShares, "Gateway should hold vault shares"
        );

        // verify vault total assets includes the deposit
        assertEq(vault.totalAssets(), DEPOSIT_AMOUNT + 1, "Vault totalAssets should be deposit + 1");

        // vault total supply = dead shares + minted shares
        uint256 deadShares = 1;
        assertEq(
            vault.totalSupply(),
            deadShares + expectedShares,
            "Vault totalSupply should be deadShares + userShares"
        );
    }

    function test_vault_registryAdminCanGrantLocalRoles() public {
        _depositToCreateVault();
        MasterVault vault = MasterVault(factory.calculateVaultAddress(address(token)));

        address manager = makeAddr("manager");
        vault.grantRole(vault.GENERAL_MANAGER_ROLE(), manager);
        assertTrue(vault.hasRole(vault.GENERAL_MANAGER_ROLE(), manager));
    }

    function test_outboundTransfer_revertsOnZeroShares() public {
        vm.prank(user);
        token.approve(address(gateway), 0);

        bytes memory userData = abi.encode(maxSubmissionCost, "");
        uint256 retryableCost = maxSubmissionCost + maxGas * gasPriceBid;
        vm.deal(user, retryableCost);

        vm.prank(user);
        vm.expectRevert("AbsYbbGateway: ZERO_SHARES");
        router.outboundTransferCustomRefund{value: retryableCost}(
            address(token), user, l2Dest, 0, maxGas, gasPriceBid, userData
        );
    }

    function _depositToCreateVault() internal {
        vm.prank(user);
        token.approve(address(gateway), DEPOSIT_AMOUNT);
        uint256 retryableCost = maxSubmissionCost + maxGas * gasPriceBid;
        vm.deal(user, retryableCost);
        vm.prank(user);
        router.outboundTransferCustomRefund{value: retryableCost}(
            address(token),
            user,
            l2Dest,
            DEPOSIT_AMOUNT,
            maxGas,
            gasPriceBid,
            abi.encode(maxSubmissionCost, "")
        );
    }

    function test_slippageTolerance_zeroMin() public {
        _depositWithSlippage(DEPOSIT_AMOUNT, 0, "");
        assertEq(_vaultShares(), DEPOSIT_AMOUNT);
    }

    function test_slippageTolerance_exactAmount() public {
        _depositWithSlippage(DEPOSIT_AMOUNT, DEPOSIT_AMOUNT, "");
        assertEq(_vaultShares(), DEPOSIT_AMOUNT);
    }

    function test_slippageTolerance_revert_exceedsActual() public {
        _depositWithSlippage(DEPOSIT_AMOUNT, DEPOSIT_AMOUNT + 1, "SLIPPAGE_EXCEEDED");
    }

    function test_slippageTolerance_exactAmount_lossyVault() public {
        _depositToCreateVault();
        _simulateVaultLoss(500e18); // halve vault balance

        uint256 sharesBefore = _vaultShares();
        _mintAndDepositWithSlippage(100e18, 200e18 - 1, "");
        assertEq(
            _vaultShares(),
            sharesBefore + 200e18 - 1,
            "Should receive shares proportional to vault loss"
        );
    }

    function test_slippageTolerance_revert_exceedsActual_lossyVault() public {
        _depositToCreateVault();
        _simulateVaultLoss(500e18); // halve vault balance

        _mintAndDepositWithSlippage(100e18, 200e18, "SLIPPAGE_EXCEEDED");
    }

    function _depositWithSlippage(
        uint256 amount,
        uint256 minReceived,
        bytes memory revertReason
    ) internal {
        vm.prank(user);
        token.approve(address(gateway), amount);
        uint256 retryableCost = maxSubmissionCost + maxGas * gasPriceBid;
        vm.deal(address(router), retryableCost);
        if (revertReason.length > 0) vm.expectRevert(revertReason);
        vm.prank(address(router));
        gateway.outboundTransferCustomRefundWithSlippageTolerance{value: retryableCost}(
            address(token),
            user,
            l2Dest,
            amount,
            maxGas,
            gasPriceBid,
            abi.encode(user, abi.encode(maxSubmissionCost, "")),
            minReceived
        );
    }

    function _mintAndDepositWithSlippage(
        uint256 amount,
        uint256 minReceived,
        bytes memory revertReason
    ) internal {
        vm.prank(user);
        token.mintAmount(amount);
        _depositWithSlippage(amount, minReceived, revertReason);
    }

    function _simulateVaultLoss(
        uint256 lossAmount
    ) internal {
        address vaultAddr = factory.calculateVaultAddress(address(token));
        uint256 desiredBalance = token.balanceOf(vaultAddr) - lossAmount;
        deal(address(token), vaultAddr, desiredBalance);
        assertEq(
            token.balanceOf(vaultAddr),
            desiredBalance,
            "Vault balance should reflect simulated loss"
        );
    }

    function _vaultShares() internal view returns (uint256) {
        address vaultAddr = factory.calculateVaultAddress(address(token));
        return MasterVault(vaultAddr).balanceOf(address(gateway));
    }

    function test_getOutboundCalldata_reportsVaultDecimals() public {
        vm.prank(user);
        token.approve(address(gateway), DEPOSIT_AMOUNT);

        bytes memory userData = abi.encode(maxSubmissionCost, "");
        uint256 retryableCost = maxSubmissionCost + maxGas * gasPriceBid;
        vm.deal(user, retryableCost);

        vm.prank(user);
        router.outboundTransferCustomRefund{value: retryableCost}(
            address(token), user, l2Dest, DEPOSIT_AMOUNT, maxGas, gasPriceBid, userData
        );

        uint8 vaultDecimals = token.decimals();

        bytes memory outboundCalldata = gateway.getOutboundCalldata(
            address(token), user, l2Dest, DEPOSIT_AMOUNT, abi.encode("test")
        );

        bytes memory expectedCalldata = abi.encodeWithSelector(
            ITokenGateway.finalizeInboundTransfer.selector,
            address(token),
            user,
            l2Dest,
            DEPOSIT_AMOUNT,
            abi.encode(
                abi.encode(
                    abi.encode("IntArbTestToken"), abi.encode("IARB"), abi.encode(vaultDecimals)
                ),
                abi.encode("test")
            )
        );

        assertEq(outboundCalldata, expectedCalldata, "Should encode vault decimals in calldata");
    }

    function test_setTokenPrefixSuffix_appliesPrefixSuffix() public {
        _depositToCreateVault();

        gateway.setTokenPrefixSuffix("Bridged ", " (YBB)", "brg", ".ybb");

        uint8 vaultDecimals = token.decimals();

        bytes memory outboundCalldata = gateway.getOutboundCalldata(
            address(token), user, l2Dest, DEPOSIT_AMOUNT, abi.encode("test")
        );

        bytes memory expectedCalldata = abi.encodeWithSelector(
            ITokenGateway.finalizeInboundTransfer.selector,
            address(token),
            user,
            l2Dest,
            DEPOSIT_AMOUNT,
            abi.encode(
                abi.encode(
                    abi.encode("Bridged IntArbTestToken (YBB)"),
                    abi.encode("brgIARB.ybb"),
                    abi.encode(vaultDecimals)
                ),
                abi.encode("test")
            )
        );

        assertEq(
            outboundCalldata, expectedCalldata, "Should apply prefix and suffix to name and symbol"
        );
    }

    function test_setTokenPrefixSuffix_revertsForNonOwner() public {
        vm.prank(user);
        vm.expectRevert("AbsYbbERC20Gateway: NOT_OWNER");
        gateway.setTokenPrefixSuffix("Bridged ", "", "brg", "");
    }

    function test_initialize_revertsOnZeroOwner() public {
        L1YbbERC20Gateway gw = new L1YbbERC20Gateway();
        vm.expectRevert("AbsYbbERC20Gateway: ZERO_OWNER");
        gw.initialize(
            l2Gateway,
            address(router),
            address(inbox),
            keccak256(type(ClonableBeaconProxy).creationCode),
            l2BeaconProxyFactory,
            address(factory),
            address(0)
        );
    }

    event TokenPrefixSuffixSet(
        string namePrefix, string nameSuffix, string symbolPrefix, string symbolSuffix
    );

    function test_setTokenPrefixSuffix_emitsEvent() public {
        vm.expectEmit(true, true, true, true, address(gateway));
        emit TokenPrefixSuffixSet("Bridged ", " (YBB)", "brg", ".ybb");
        gateway.setTokenPrefixSuffix("Bridged ", " (YBB)", "brg", ".ybb");
    }

    function test_getOutboundCalldata_asymmetricPrefixOnly() public {
        _depositToCreateVault();
        // name: prefix only; symbol: suffix only
        gateway.setTokenPrefixSuffix("pfx-", "", "", "-sfx");

        uint8 vaultDecimals = token.decimals();
        bytes memory outboundCalldata = gateway.getOutboundCalldata(
            address(token), user, l2Dest, DEPOSIT_AMOUNT, abi.encode("test")
        );

        bytes memory expectedCalldata = abi.encodeWithSelector(
            ITokenGateway.finalizeInboundTransfer.selector,
            address(token),
            user,
            l2Dest,
            DEPOSIT_AMOUNT,
            abi.encode(
                abi.encode(
                    abi.encode("pfx-IntArbTestToken"),
                    abi.encode("IARB-sfx"),
                    abi.encode(vaultDecimals)
                ),
                abi.encode("test")
            )
        );
        assertEq(outboundCalldata, expectedCalldata, "Should apply asymmetric prefix/suffix");
    }

    function test_getOutboundCalldata_parseFailPassthrough() public {
        // Address with no code: staticcall returns empty bytes for name/symbol/decimals,
        // so BytesParser.toString fails and _applyPrefixSuffix must return the original bytes.
        address brokenToken = makeAddr("brokenToken");
        gateway.setTokenPrefixSuffix("Bridged ", " (YBB)", "brg", ".ybb");

        bytes memory outboundCalldata = gateway.getOutboundCalldata(
            brokenToken, user, l2Dest, DEPOSIT_AMOUNT, abi.encode("test")
        );

        bytes memory empty = new bytes(0);
        bytes memory expectedCalldata = abi.encodeWithSelector(
            ITokenGateway.finalizeInboundTransfer.selector,
            brokenToken,
            user,
            l2Dest,
            DEPOSIT_AMOUNT,
            abi.encode(abi.encode(empty, empty, empty), abi.encode("test"))
        );
        assertEq(
            outboundCalldata,
            expectedCalldata,
            "Parse failure should leave original bytes untouched"
        );
    }

    function test_supportsInterface_slippageTolerance() public {
        assertTrue(
            gateway.supportsInterface(
                gateway.outboundTransferCustomRefundWithSlippageTolerance.selector
            ),
            "slippage-tolerance selector should be supported"
        );
        assertTrue(
            gateway.supportsInterface(gateway.outboundTransferCustomRefund.selector),
            "outboundTransferCustomRefund selector should still be supported"
        );
        assertFalse(gateway.supportsInterface(bytes4(0)), "zero selector should not be supported");
    }
}
