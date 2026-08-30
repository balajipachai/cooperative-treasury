"use client";

import { useEffect, useMemo, useState, type CSSProperties } from "react";
import { formatEther } from "viem";
import {
  useAccount,
  useConnect,
  useDisconnect,
  useReadContract,
  useReadContracts,
  useWaitForTransactionReceipt,
  useWriteContract,
} from "wagmi";
import { injected } from "wagmi/connectors";
import { treasuryAbi, treasuryAddress } from "@/lib/contract";

type MemberRow = {
  address: `0x${string}`;
  shares: bigint;
  accruedBalance: bigint;
  isActive: boolean;
  sharePercentageBps: bigint;
};

export default function Home() {
  // wagmi restores a previously-authorized connection on mount, which happens after
  // the server-rendered (always-disconnected) HTML is sent. Gating wallet-dependent UI
  // behind `mounted` keeps the first client render identical to the server render, so
  // React doesn't hit a hydration mismatch when the real connection state arrives.
  const [mounted, setMounted] = useState(false);
  useEffect(() => setMounted(true), []);

  const { address, isConnected: accountIsConnected } = useAccount();
  const isConnected = mounted && accountIsConnected;
  const { connect } = useConnect();
  const { disconnect } = useDisconnect();

  const { data: memberAddresses, refetch: refetchMembers } = useReadContract({
    address: treasuryAddress,
    abi: treasuryAbi,
    functionName: "getAllMembers",
  });

  const { data: protocolAccruedBalance, refetch: refetchProtocolBalance } = useReadContract({
    address: treasuryAddress,
    abi: treasuryAbi,
    functionName: "protocolAccruedBalance",
  });

  const memberDetailContracts = useMemo(
    () =>
      (memberAddresses ?? []).flatMap((member) => [
        {
          address: treasuryAddress,
          abi: treasuryAbi,
          functionName: "getMember",
          args: [member],
        } as const,
        {
          address: treasuryAddress,
          abi: treasuryAbi,
          functionName: "getMemberSharePercentageBps",
          args: [member],
        } as const,
      ]),
    [memberAddresses]
  );

  const { data: memberDetails, refetch: refetchDetails } = useReadContracts({
    contracts: memberDetailContracts,
    query: { enabled: memberDetailContracts.length > 0 },
  });

  const members: MemberRow[] = useMemo(() => {
    if (!memberAddresses || !memberDetails) return [];
    return memberAddresses.map((member, i) => {
      const memberResult = memberDetails[i * 2];
      const percentageResult = memberDetails[i * 2 + 1];
      const [shares, accruedBalance, isActive] =
        memberResult?.status === "success"
          ? (memberResult.result as [bigint, bigint, boolean])
          : [0n, 0n, false];
      const sharePercentageBps = percentageResult?.status === "success" ? (percentageResult.result as bigint) : 0n;
      return { address: member, shares, accruedBalance, isActive, sharePercentageBps };
    });
  }, [memberAddresses, memberDetails]);

  const myRow = members.find((m) => m.address.toLowerCase() === address?.toLowerCase());

  const { writeContract, data: withdrawHash, isPending: isWithdrawPending, error: withdrawError } = useWriteContract();
  const { isLoading: isWithdrawConfirming, isSuccess: isWithdrawConfirmed } = useWaitForTransactionReceipt({
    hash: withdrawHash,
  });

  function handleWithdraw() {
    writeContract({
      address: treasuryAddress,
      abi: treasuryAbi,
      functionName: "withdraw",
    });
  }

  if (isWithdrawConfirmed) {
    refetchMembers();
    refetchDetails();
    refetchProtocolBalance();
  }

  return (
    <main style={{ maxWidth: 720, margin: "0 auto", padding: "2rem 1rem", fontFamily: "sans-serif" }}>
      <h1>Cooperative Treasury</h1>

      <section style={{ marginBottom: "1.5rem" }}>
        {isConnected ? (
          <div>
            <p>
              Connected as <code>{address}</code>
            </p>
            <button onClick={() => disconnect()}>Disconnect</button>
          </div>
        ) : (
          <button onClick={() => connect({ connector: injected() })}>Connect Wallet</button>
        )}
      </section>

      <section style={{ marginBottom: "1.5rem" }}>
        <h2>Members</h2>
        <table style={{ width: "100%", borderCollapse: "collapse" }}>
          <thead>
            <tr>
              <th style={cellStyle}>Address</th>
              <th style={cellStyle}>Raw shares (bps)</th>
              <th style={cellStyle}>Effective %</th>
              <th style={cellStyle}>Accrued balance</th>
            </tr>
          </thead>
          <tbody>
            {members.map((m) => (
              <tr key={m.address}>
                <td style={cellStyle}>
                  <code>{m.address}</code>
                </td>
                <td style={cellStyle}>{m.shares.toString()}</td>
                <td style={cellStyle}>{(Number(m.sharePercentageBps) / 100).toFixed(2)}%</td>
                <td style={cellStyle}>{formatEther(m.accruedBalance)} ETH</td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>

      <section style={{ marginBottom: "1.5rem" }}>
        <h2>Protocol balance</h2>
        <p>{protocolAccruedBalance !== undefined ? `${formatEther(protocolAccruedBalance)} ETH` : "-"}</p>
      </section>

      <section>
        <h2>Withdraw my share</h2>
        {isConnected ? (
          <>
            <p>Your accrued balance: {myRow ? `${formatEther(myRow.accruedBalance)} ETH` : "0 ETH"}</p>
            <button
              onClick={handleWithdraw}
              disabled={!myRow || myRow.accruedBalance === 0n || isWithdrawPending || isWithdrawConfirming}
            >
              {isWithdrawPending || isWithdrawConfirming ? "Withdrawing..." : "Withdraw my share"}
            </button>
            {isWithdrawConfirmed && <p>Withdrawal confirmed.</p>}
            {withdrawError && <p style={{ color: "crimson" }}>{withdrawError.message}</p>}
          </>
        ) : (
          <p>Connect your wallet to withdraw.</p>
        )}
      </section>
    </main>
  );
}

const cellStyle: CSSProperties = {
  border: "1px solid #ccc",
  padding: "0.5rem",
  textAlign: "left",
  fontSize: "0.85rem",
};
