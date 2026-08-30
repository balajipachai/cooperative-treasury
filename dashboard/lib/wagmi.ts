import { createConfig, http } from "wagmi";
import { injected } from "wagmi/connectors";
import { baseSepolia } from "viem/chains";

const rpcUrl = process.env.NEXT_PUBLIC_RPC_URL || baseSepolia.rpcUrls.default.http[0];

export const wagmiConfig = createConfig({
  chains: [baseSepolia],
  connectors: [injected()],
  transports: {
    [baseSepolia.id]: http(rpcUrl),
  },
});
