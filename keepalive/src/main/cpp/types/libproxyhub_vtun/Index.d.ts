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

export interface NativeProtectSocketResult {
  ok: boolean;
  netId: number;
  errorCode: number;
}

export interface NativeProtectStats {
  physicalNetId: number;
  epoch: number;
  okCount: number;
  errCount: number;
  lastErrorCode: number;
}

export interface NativeResolveHostResult {
  ok: boolean;
  netId: number;
  errorCode: number;
  addresses: string[];
}

export const openVirtualTun: (mtu: number) => VirtualTunOpenResult;
export const rebindRemote: (host: string, udpPort: number, sessionToken: number) => boolean;
export const getBridgeStats: () => VirtualTunBridgeStats;
export const closeVirtualTun: (closeClientFd?: boolean) => void;
export const setPhysicalNet: (netId: number, epoch: number) => void;
export const protectSocket: (socketFd: number) => NativeProtectSocketResult;
export const getProtectStats: () => NativeProtectStats;
export const resolveHostOnPhysicalNet: (host: string, family?: number) => Promise<NativeResolveHostResult>;
