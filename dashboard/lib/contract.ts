import type { Address } from "viem";

export const treasuryAddress = process.env.NEXT_PUBLIC_CONTRACT_ADDRESS as Address;

/**
 * Minimal ABI covering only what the dashboard reads/writes. Regenerate from
 * out/CooperativeTreasury.sol/CooperativeTreasury.json after `forge build` if the
 * contract's public interface changes.
 */
export const treasuryAbi = [
  {
    type: "function",
    name: "getAllMembers",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "address[]" }],
  },
  {
    type: "function",
    name: "getMember",
    stateMutability: "view",
    inputs: [{ name: "member", type: "address" }],
    outputs: [
      { name: "shares", type: "uint256" },
      { name: "accruedBalance", type: "uint256" },
      { name: "isActive", type: "bool" },
    ],
  },
  {
    type: "function",
    name: "getMemberSharePercentageBps",
    stateMutability: "view",
    inputs: [{ name: "member", type: "address" }],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "totalShares",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "protocolAccruedBalance",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "withdraw",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [],
  },
] as const;
