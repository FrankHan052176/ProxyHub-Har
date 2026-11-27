export interface VirtualTunOpenResult {
  tunFd: number;
  localUdpPort: number;
}

export interface VirtualTunBridgeStats {
  active: boolean;
  tunFd: number;
  localUdpPort: number;
  remoteUdpPort: number;
  sessionToken: number;
  rxPackets: number;
  txPackets: number;
  rxBytes: number;
  txBytes: number;
}

export const openVirtualTun: (mtu: number) => VirtualTunOpenResult;
export const rebindRemote: (host: string, udpPort: number, sessionToken: number) => boolean;
export const getBridgeStats: () => VirtualTunBridgeStats;
export const closeVirtualTun: (closeClientFd?: boolean) => void;
