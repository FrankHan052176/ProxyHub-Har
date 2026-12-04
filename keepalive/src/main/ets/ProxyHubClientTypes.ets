export type RouteAction = 'proxy' | 'direct' | 'reject';
export type DnsMatchType = 'exact' | 'suffix' | 'keyword';
export type DnsAction = 'static' | 'block' | 'upstream' | 'direct';
export type LoopBypassMode = 'self_protect' | 'blocked_app';
export type PhysicalNetBearer = 'wifi' | 'cellular' | 'ethernet' | 'bluetooth' | 'other' | 'none';
export type ResolveHostFamily = 'all' | 'ipv4' | 'ipv6';

export interface PhysicalNetInfo {
  /** Authoritative physical network ID (`0` when no physical network is currently available). */
  netId: number;
  /** Physical bearer type (`wifi`, `cellular`, `ethernet`, `bluetooth`, `other`, `none`). */
  bearer: PhysicalNetBearer;
  /** Whether HarmonyOS NetManager has validated connectivity (`NET_CAPABILITY_VALIDATED`). */
  validated: boolean;
  /** Physical interface name when available (e.g. `wlan0`, `rmnet0`). */
  interfaceName: string;
  /** Non-loopback DNS server IP addresses of the physical network (without port). */
  dnsServers: string[];
  /** Monotonically increasing change counter owned by ProxyHub. */
  epoch: number;
  /** Wall-clock timestamp (ms) when ProxyHub last observed a change. */
  updatedAtMs: number;
}

export interface ProtectSocketResult {
  ok: boolean;
  netId: number;
  errorCode: number;
  message: string;
}

export interface ProtectStats {
  physicalNetId: number;
  epoch: number;
  okCount: number;
  errCount: number;
  lastErrorCode: number;
}

export interface ResolveHostResult {
  ok: boolean;
  netId: number;
  errorCode: number;
  addresses: string[];
  message: string;
}

export interface L3TunConfig {
  tunIp?: string;
  mtu?: number;
  respondIcmp?: boolean;
  inboundLocalProxy?: boolean;
}

export interface L3TunSessionInfo {
  host: string;
  udpPort: number;
  sessionToken: number;
  hubTunIp: string;
  clientTunIp: string;
  mtu: number;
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

export interface RouteRuleInput {
  cidr: string;
  action: RouteAction;
  comment?: string;
}

export interface DnsRuleInput {
  id: string;
  match: DnsMatchType;
  pattern: string;
  action: DnsAction;
  answerIp?: string;
  dnsServer?: string;
  comment?: string;
}

export interface DnsPolicyInput {
  servers: string[];
  rules: DnsRuleInput[];
}

/**
 * Optional background task settings. Disabled by default.
 * Host apps enabling `keepAlive` must declare `ohos.permission.KEEP_BACKGROUND_RUNNING`
 * and `abilities[].backgroundModes: ["dataTransfer"]` in their own `module.json5`.
 */
export interface KeepAliveOptions {
  /** Enable background running task. Default: true when an options object is passed; false overall when omitted. */
  enabled?: boolean;
  /** Notification title displayed while running in background. */
  title?: string;
  /** Secondary notification label. */
  subtitle?: string;
  /** Periodic notification refresh interval in ms (15_000..300_000). Default: 120_000 ms. */
  refreshIntervalMs?: number;
  /** Opt-in continuousTaskSuspend listener. Default: false. */
  observeSuspend?: boolean;
}

export interface PolicyPatch {
  routes?: RouteRuleInput[];
  dns?: DnsPolicyInput;
  priority?: number;
  /** L3 TUN virtual IP address used for 1:1 SNAT/DNAT. */
  tunIp?: string;
  /** L3 TUN MTU (576..9000). */
  mtu?: number;
  /** Whether ProxyHub responds to inbound ICMP echo requests targeting `tunIp`. */
  respondIcmp?: boolean;
  /** Whether ProxyHub relays inbound TCP targeting `tunIp:<port>` to `127.0.0.1:<port>`. */
  inboundLocalProxy?: boolean;
}

export interface ProxyHubClientEvent {
  type: string;
  ts: number;
  message: string;
  code?: number;
}

export interface ProxyHubClientSnapshot {
  running: boolean;
  connected: boolean;
  registered: boolean;
  keepAliveEnabled: boolean;
  clientId: string;
  displayName: string;
  priority: number;
  bypassMode: LoopBypassMode;
  endpoint: string;
  discoveredVia: 'none' | 'manual' | 'datashare_direct';
  taskState: string;
  notificationPublishCount: number;
  notificationFailCount: number;
  heartbeatSentCount: number;
  heartbeatAckCount: number;
  routeCount: number;
  dnsServerCount: number;
  dnsRuleCount: number;
  l3TunUdpPort: number;
  l3TunFd: number;
  l3SessionToken: number;
  physicalNetId: number;
  physicalNetBearer: PhysicalNetBearer;
  physicalNetValidated: boolean;
  physicalNetEpoch: number;
  lastAckMessage: string;
  lastError: string;
}

export interface ProxyHubClientConfig {
  /** Unique client identifier; defaults to context.abilityInfo.bundleName. */
  clientId?: string;
  /** Human-readable display name shown in ProxyHub UI; defaults to clientId. */
  displayName?: string;
  /**
   * Optional app icon raw bytes (PNG/JPEG/WebP/SVG, recommended <= 64 KB).
   * Example: `await context.resourceManager.getMediaContent($r('app.media.app_icon').id)`.
   */
  iconBytes?: Uint8Array | ArrayBuffer;
  /** Optional pre-encoded base64 icon string (used if iconBytes is not provided). */
  iconBase64?: string;
  /** Policy priority (higher wins over lower). Default: 50. */
  priority?: number;
  /**
   * Optional explicit ProxyHub WebSocket URL (e.g. 'ws://127.0.0.1:33771').
   * Leave omitted/empty to auto-discover ProxyHub's live dynamic port via DataShare.
   */
  endpoint?: string;
  /** Target ProxyHub bundleName used for DataShare discovery. Default: 'top.frankhan.proxyhub'. */
  hubBundleName?: string;
  /** Heartbeat send interval in ms. Default: 20_000 ms. */
  heartbeatIntervalMs?: number;
  /** Hub lease timeout in ms after which Hub revokes routes & DNS rules. Default: 75_000 ms. */
  heartbeatTimeoutMs?: number;
  /**
   * Loop-avoidance mode preventing this app's outbound underlay traffic from re-entering ProxyHub's VPN TUN.
   * - `'self_protect'` (default): Client protects underlay sockets via `session.protectSocket(fd)` /
   *   native `proxyhub_protect_socket(fd)` using ProxyHub's authoritative physical network ID,
   *   achieving zero-restart VPN updates and leaving VPN app allowlist/blocklist untouched.
   * - `'blocked_app'`: Optional fallback for engines without a socket protect hook; ProxyHub adds
   *   `clientId` to `VpnConfig.blockedApplications`.
   */
  bypassMode?: LoopBypassMode;
  /** L3 TUN virtual IP address (e.g. '10.144.144.2'); may be omitted and updated later via `patchPolicy({ tunIp })`. */
  tunIp?: string;
  /** L3 TUN MTU (576..9000). Default: 1500. */
  mtu?: number;
  /** Whether ProxyHub responds to inbound ICMP echo requests targeting `tunIp`. Default: true. */
  respondIcmp?: boolean;
  /** Whether ProxyHub relays inbound TCP targeting `tunIp:<port>` to `127.0.0.1:<port>`. Default: false. */
  inboundLocalProxy?: boolean;
  /** Initial CIDR routing rules contributed by this app. */
  routes?: RouteRuleInput[];
  /** Initial DNS servers and DNS rules contributed by this app. */
  dns?: DnsPolicyInput;
  /**
   * Optional background keep-alive configuration. Default: false (disabled).
   * Pass `true` to enable with default notification labels, or a `KeepAliveOptions` object to customize.
   */
  keepAlive?: boolean | KeepAliveOptions;
  /** Auto-reconnect and re-register on unexpected disconnect. Default: true. */
  autoReconnect?: boolean;
  /**
   * Called on initial physical network sync (`previous === undefined`) and whenever ProxyHub detects
   * an authoritative physical network switch (Wi-Fi <-> Cellular, validation, DNS update, or disconnect).
   */
  onNetworkChange?: (net: PhysicalNetInfo, previous?: PhysicalNetInfo) => void;
  onStateChange?: (snapshot: ProxyHubClientSnapshot) => void;
  onEvent?: (event: ProxyHubClientEvent) => void;
}

export interface RegisterL3TunOptions extends ProxyHubClientConfig {}

export interface UnregisterOptions {
  /**
   * Whether to also close the POSIX `tunFd` returned to the caller on L3 TUN unregister.
   * Default: false (prevents double-close when a native C/Rust/Go engine owns closing `tunFd`).
   */
  closeTunFd?: boolean;
}
