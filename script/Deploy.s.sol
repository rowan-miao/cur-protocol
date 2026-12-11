// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Script.sol";
import "../src/core/CURToken.sol";
import "../src/core/sCUR.sol";
import "../src/core/CURStaking.sol";
import "../src/core/EcosystemNFT.sol";
import "../src/modules/veCURLock.sol";
import "../src/modules/NFTChecker.sol";
import "../src/modules/IncentiveGauge.sol";
import "../src/modules/RevenueRebatePool.sol";
import "../src/modules/Airdrop.sol";
import "@openzeppelin/contracts/finance/VestingWallet.sol";
import "@openzeppelin/contracts/governance/TimelockController.sol";

contract DeployScript is Script {
    uint256 constant PRECISION = 1e18;

    uint256 constant STAKING_REWARD = 40_000_000 * PRECISION;

    uint256 constant ECO_FUND = 25_000_000 * PRECISION;

    uint256 constant TEAM = 15_000_000 * PRECISION;

    uint256 constant AIRDROP = 10_000_000 * PRECISION;

    uint256 constant TREASURY = 10_000_000 * PRECISION;

    uint256 constant TIMELOCK_DELAY = 3 days;

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        address deployer = vm.addr(deployerPrivateKey);
        address multisig = vm.envAddress("MULTISIG");
        address guardianMultisig = vm.envAddress("GUARDIAN_ADDRESS");

        address team = vm.envAddress("TEAM_ADDRESS");
        address eco = vm.envAddress("ECO_ADDRESS");
        address treasury = vm.envAddress("TREASURY_ADDRESS");

        require(multisig != address(0), "MULTISIG is zero");
        require(guardianMultisig != address(0), "GUARDIAN_ADDRESS is zero");
        require(multisig != guardianMultisig, "Guardian should differ from Multisig");
        require(team != address(0), "TEAM_ADDRESS is zero");
        require(eco != address(0), "ECO_ADDRESS is zero");
        require(treasury != address(0), "TREASURY_ADDRESS is zero");

        console.log("========================================");
        console.log("CUR Protocol Deployment");
        console.log("========================================");
        console.log("Deployer:", deployer);
        console.log("Multisig:", multisig);

        vm.startBroadcast(deployerPrivateKey);

        // ============================================
        // Deploy TimelockController
        // ============================================

        address[] memory proposers = new address[](1);
        proposers[0] = multisig;

        address[] memory executors = new address[](1);
        executors[0] = address(0);

        TimelockController timelock = new TimelockController(TIMELOCK_DELAY, proposers, executors, deployer);
        console.log("TimelockController:", address(timelock));
        console.log("Timelock delay:", TIMELOCK_DELAY);

        CURToken curToken = new CURToken();
        console.log("CURToken:", address(curToken));

        sCUR sCURToken = new sCUR(address(curToken), address(0));
        console.log("sCUR:", address(sCURToken));

        NFTChecker nftChecker = new NFTChecker(address(0));
        console.log("NFTChecker:", address(nftChecker));

        CURStaking staking = new CURStaking(address(curToken), address(sCURToken), address(0), address(0), address(0));
        console.log("CURStaking:", address(staking));

        veCURLock veLock = new veCURLock(address(sCURToken), address(nftChecker), address(0));
        console.log("veCURLock:", address(veLock));

        RevenueRebatePool revenue = new RevenueRebatePool(address(curToken), address(sCURToken), address(staking));
        console.log("RevenueRebatePool:", address(revenue));

        sCURToken.addMinter(address(revenue));
        console.log("RevenueRebatePool added as minter for sCUR");

        IncentiveGauge gauge = new IncentiveGauge(
            address(curToken), address(sCURToken), address(staking), address(veLock), address(revenue)
        );
        console.log("IncentiveGauge:", address(gauge));

        sCURToken.setIncentiveGauge(address(gauge));
        sCURToken.setCurStaking(address(staking));
        sCURToken.setGuardian(guardianMultisig);
        console.log("sCUR dependencies set");

        nftChecker.setVeLock(address(veLock));
        nftChecker.setGuardian(guardianMultisig);
        console.log("NFTChecker dependencies set");

        staking.setGauge(address(gauge));
        staking.setVeLock(address(veLock));
        staking.setRevenueRebatePool(address(revenue));
        staking.setGuardian(guardianMultisig);
        console.log("CURStaking dependencies set");

        veLock.setIncentiveGauge(address(gauge));
        veLock.setCurStaking(address(staking));
        veLock.setGuardian(guardianMultisig);
        console.log("veCURLock dependencies set");

        gauge.setGuardian(guardianMultisig);
        console.log("IncentiveGauge dependencies set");

        revenue.setGauge(address(gauge));
        revenue.setGuardian(guardianMultisig);
        console.log("RevenueRebatePool dependencies set");

        // =========================================================
        // Deploy Ecosystem NFT Collections & Whitelist them
        // =========================================================

        // 1. 合作伙伴 NFT (中级)
        EcosystemNFT partnerNFT = new EcosystemNFT("CUR Partner", "CUR-P");
        nftChecker.addWhiteListedContract(address(partnerNFT), nftChecker.TIER_MID());
        console.log("Partner NFT (MID) deployed & whitelisted:", address(partnerNFT));

        // 2. 季度贡献者 NFT (中级)
        EcosystemNFT contributorNFT = new EcosystemNFT("CUR Contributor", "CUR-C");
        nftChecker.addWhiteListedContract(address(contributorNFT), nftChecker.TIER_MID());
        console.log("Contributor NFT (MID) deployed & whitelisted:", address(contributorNFT));

        // 3. 协议治理 NFT (中级)
        EcosystemNFT governanceNFT = new EcosystemNFT("CUR Governance", "CUR-G");
        nftChecker.addWhiteListedContract(address(governanceNFT), nftChecker.TIER_MID());
        console.log("Governance NFT (MID) deployed & whitelisted:", address(governanceNFT));

        // 4. 高级成就 NFT (高级)
        EcosystemNFT achievementNFT = new EcosystemNFT("CUR Achievement", "CUR-A");
        nftChecker.addWhiteListedContract(address(achievementNFT), nftChecker.TIER_HIGH());
        console.log("Achievement NFT (HIGH) deployed & whitelisted:", address(achievementNFT));

        // 5. 传奇 NFT (高级)
        EcosystemNFT legendNFT = new EcosystemNFT("CUR Legend", "CUR-L");
        nftChecker.addWhiteListedContract(address(legendNFT), nftChecker.TIER_HIGH());
        console.log("Legend NFT (HIGH) deployed & whitelisted:", address(legendNFT));

        // =========================================================
        // Deploy Airdrop & Vesting
        // =========================================================

        Airdrop airdrop = new Airdrop(address(curToken));
        console.log("Airdrop:", address(airdrop));

        // =========================================================
        // Deploy Team VestingWallet
        // =========================================================

        uint64 start = uint64(block.timestamp + 180 days);
        uint64 vestingDuration = uint64(1460 days);

        VestingWallet teamVesting = new VestingWallet(team, start, vestingDuration);
        console.log("TeamVesting:", address(teamVesting));

        // =========================================================
        //  CUR distribution (BEFORE ownership transfer)
        // =========================================================

        curToken.transfer(address(gauge), STAKING_REWARD);
        console.log("Transferred 40M CUR to IncentiveGauge");

        curToken.transfer(eco, ECO_FUND);
        console.log("Transferred 25M CUR to Eco");

        curToken.transfer(address(teamVesting), TEAM);
        console.log("Transferred 15M CUR to TeamVesting");

        curToken.transfer(address(airdrop), AIRDROP);
        console.log("Transferred 10M CUR to Airdrop");

        curToken.transfer(treasury, TREASURY);
        console.log("Transferred 10M CUR to Treasury");

        require(curToken.balanceOf(deployer) == 0, "CUR distribution failed");
        console.log("CUR distribution completed");

        // =========================================================
        // Transfer ownership to Timelock
        // =========================================================

        sCURToken.transferOwnership(address(timelock));
        console.log("sCUR ownership -> Timelock");

        staking.transferOwnership(address(timelock));
        console.log("CURStaking ownership -> Timelock");

        gauge.transferOwnership(address(timelock));
        console.log("IncentiveGauge ownership -> Timelock");

        veLock.transferOwnership(address(timelock));
        console.log("veCURLock ownership -> Timelock");

        revenue.transferOwnership(address(timelock));
        console.log("RevenueRebatePool ownership -> Timelock");

        nftChecker.transferOwnership(address(timelock));
        console.log("NFTChecker ownership -> Timelock");

        airdrop.transferOwnership(address(timelock));
        console.log("Airdrop ownership -> Timelock");

        partnerNFT.transferOwnership(address(timelock));
        contributorNFT.transferOwnership(address(timelock));
        governanceNFT.transferOwnership(address(timelock));
        achievementNFT.transferOwnership(address(timelock));
        legendNFT.transferOwnership(address(timelock));
        console.log("All EcosystemNFT ownerships -> Timelock");

        // =========================================================
        // Renounce deployer's Timelock admin role
        // =========================================================

        bytes32 defaultAdminRole = timelock.DEFAULT_ADMIN_ROLE();
        require(timelock.hasRole(defaultAdminRole, deployer), "Deployer is not Timelock admin");

        timelock.grantRole(defaultAdminRole, multisig);
        console.log("Multisig granted Timelock admin role");

        timelock.renounceRole(defaultAdminRole, deployer);
        console.log("Deployer Timelock admin role renounced");

        // =========================================================
        // Final verification
        // =========================================================

        require(sCURToken.owner() == address(timelock), "sCUR owner mismatch");
        require(staking.owner() == address(timelock), "CURStaking owner mismatch");
        require(gauge.owner() == address(timelock), "Gauge owner mismatch");
        require(veLock.owner() == address(timelock), "veCURLock owner mismatch");
        require(revenue.owner() == address(timelock), "Revenue owner mismatch");
        require(nftChecker.owner() == address(timelock), "NFTChecker owner mismatch");
        require(partnerNFT.owner() == address(timelock), "Partner NFT owner mismatch");
        require(contributorNFT.owner() == address(timelock), "Contributor NFT owner mismatch");
        require(governanceNFT.owner() == address(timelock), "Governance NFT owner mismatch");
        require(achievementNFT.owner() == address(timelock), "Achievement NFT owner mismatch");
        require(legendNFT.owner() == address(timelock), "Legend NFT owner mismatch");
        require(airdrop.owner() == address(timelock), "Airdrop owner mismatch");

        require(timelock.hasRole(timelock.PROPOSER_ROLE(), multisig), "Multisig proposer missing");
        require(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)), "Open executor missing");
        require(!timelock.hasRole(defaultAdminRole, deployer), "Deployer still has Timelock admin");

        require(address(veLock.curStaking()) == address(staking), "Deployment Error: veLock curStaking not set");
        require(address(staking.gauge()) == address(gauge), "Deployment Error: staking gauge not set");
        require(address(staking.veLock()) == address(veLock), "Deployment Error: staking veLock not set");
        require(sCURToken.minters(address(revenue)), "Deployment Error: revenue pool not a minter");
        require(address(revenue.gauge()) == address(gauge), "Deployment Error: revenue gauge not set");

        console.log("========================================");
        console.log("Deployment completed successfully");
        console.log("Timelock:", address(timelock));
        console.log("========================================");

        vm.stopBroadcast();
    }
}
