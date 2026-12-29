pragma solidity ^0.8.18;

import "../utils/LBTSATestUtils.sol";
/*
Admin
- ✅set TSA params within bounds
- ✅approve Module
- ✅set and revoke share keeper
*/

contract BaseTSA_Admin is LBTSATestUtils {
  function setUp() public override {
    super.setUp();
    deployPredeposit(address(0));
    upgradeToLBTSA();
    setupLBTSA();
  }

  function testCanSetTSAParams() public {
    BaseTSA.BaseTSAAddresses memory baseAddresses = lbtsa.getBaseTSAAddresses();

    assertEq(address(baseAddresses.subAccounts), address(subAccounts));
    assertEq(address(baseAddresses.auction), address(auction));
    assertEq(address(baseAddresses.cash), address(cash));
    assertEq(address(baseAddresses.wrappedDepositAsset), address(markets[MARKET].base));
    assertEq(address(baseAddresses.depositAsset), address(markets[MARKET].erc20));
    assertEq(address(baseAddresses.manager), address(srm));
    assertEq(address(baseAddresses.matching), address(matching));

    BaseTSA.TSAParams memory params = lbtsa.getTSAParams();

    params.managementFee = 0.02e18 + 1;

    vm.expectRevert(BaseTSA.BTSA_InvalidParams.selector);
    lbtsa.setTSAParams(params);

    params.managementFee = 0.02e18;
    params.depositScale = 10e18;
    params.withdrawScale = 8e18;

    vm.expectRevert(BaseTSA.BTSA_InvalidParams.selector);
    lbtsa.setTSAParams(params);

    params.withdrawScale = 12e18;

    vm.expectRevert(BaseTSA.BTSA_InvalidParams.selector);
    lbtsa.setTSAParams(params);

    params.depositScale = 1;
    params.withdrawScale = 0;

    // division by 0
    vm.expectRevert();
    lbtsa.setTSAParams(params);

    params.depositScale = 0;
    params.withdrawScale = 1;

    vm.expectRevert(BaseTSA.BTSA_InvalidParams.selector);
    lbtsa.setTSAParams(params);
  }

  function testCanApproveModule() public {
    lbtsa.approveModule(address(tradeModule), type(uint).max);
    assertEq(markets[MARKET].erc20.allowance(address(tsa), address(tradeModule)), type(uint).max);

    lbtsa.approveModule(address(tradeModule), 0);
    assertEq(markets[MARKET].erc20.allowance(address(tsa), address(tradeModule)), 0);

    vm.expectRevert(BaseTSA.BTSA_ModuleNotPartOfMatching.selector);
    lbtsa.approveModule(address(alice), type(uint).max);
  }

  function testCanSetShareKeeper() public {
    lbtsa.setShareKeeper(address(this), true);
    assertTrue(lbtsa.shareKeeper(address(this)));
    lbtsa.setShareKeeper(address(this), false);
    assertTrue(!tsa.shareKeeper(address(this)));
  }
}
