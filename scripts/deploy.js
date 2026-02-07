const hre = require("hardhat");

async function main() {
  console.log("Deploying BountyBoard to XRPL EVM Sidechain...\n");

  const [deployer] = await hre.ethers.getSigners();
  console.log("Deployer:", deployer.address);
  
  const balance = await hre.ethers.provider.getBalance(deployer.address);
  console.log("Balance:", hre.ethers.formatEther(balance), "XRP\n");

  const BountyBoard = await hre.ethers.getContractFactory("BountyBoard");
  const bountyBoard = await BountyBoard.deploy();
  await bountyBoard.waitForDeployment();

  const address = await bountyBoard.getAddress();
  console.log("✅ BountyBoard deployed to:", address);
  console.log("\nExplorer:", `https://explorer.xrplevm.org/address/${address}`);
  
  // Log contract settings
  console.log("\nContract Settings:");
  console.log("- Platform Fee:", (await bountyBoard.platformFeeBps()).toString(), "bps (2.5%)");
  console.log("- Min Bounty:", hre.ethers.formatEther(await bountyBoard.minBountyAmount()), "XRP");
  console.log("- Default Deadline:", (await bountyBoard.defaultDeadline() / 86400n).toString(), "days");
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });
