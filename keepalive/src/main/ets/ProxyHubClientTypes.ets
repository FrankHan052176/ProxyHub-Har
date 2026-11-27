import { LiveViewNotificationConfig, TrafficFloorConfig } from './KeepAliveTypes';

export type RouteAction = 'proxy' | 'direct' | 'reject';
export type DnsMatchType = 'exact' | 'suffix' | 'keyword';
export type DnsAction = 'static' | 'block' | 'upstream' | 'direct';
export type UpstreamType = 'socks5' | 'direct' | 'l3_tun';
export type LoopBypassMode = 'self_protect' | 'blocked_app';

export interface UpstreamEndpoint {
  type: UpstreamType;
  host?: string;
  port?: number;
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
  clientId: string;
  displayName: string;
  priority: number;
  bypassMode: LoopBypassMode;
  endpoint: string;
  discoveredVia: 'none' | 'manual' | 'datashare_direct' | 'datashare_handshake';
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
  lastAckMessage: string;
  lastError: string;
}

export interface ProxyHubClientConfig {
  /** Unique client identifier; defaults to context.abilityInfo.bundleName. */
  clientId?: string;
  /** Human-readable display name shown in ProxyHub UI. */
  displayName: string;
  /**
   * Optional app icon raw bytes (PNG/JPEG/WebP/SVG, recommended <= 64 KB).
   * Example: `await context.resourceManager.getMediaContent($r('app.media.app_icon').id)`.
   * Displayed alongside displayName in ProxyHub UI to distinguish connected third-party apps.
   */
  iconBytes?: Uint8Array | ArrayBuffer;
  /** Optional pre-encoded base64 icon string (used if iconBytes is not provided). */
  iconBase64?: string;
  /** Policy priority (higher wins over lower; built-in rules have priority 0). Default: 50. */
  priority: number;
  /**
   * Optional explicit ProxyHub WebSocket URL (e.g. 'ws://127.0.0.1:33771').
   * Leave omitted/empty to auto-discover ProxyHub's live dynamic port via HarmonyOS 26+ DataShare!
   */
  endpoint?: string;
  /** Target ProxyHub bundleName used for DataShare discovery when endpoint is omitted. Default: 'top.frankhan.proxyhub'. */
  hubBundleName?: string;
  /** DataShare discovery timeout in ms. Default: 5000 ms. */
  discoveryTimeoutMs?: number;
  /** Heartbeat send interval in ms. Default: 20_000 ms. */
  heartbeatIntervalMs?: number;
  /** Hub lease timeout in ms after which Hub revokes routes & DNS rules if no heartbeat arrives. Default: 75_000 ms. */
  heartbeatTimeoutMs?: number;
  /**
   * Loop-avoidance mode preventing this app's outbound tunnel/proxy traffic from re-entering ProxyHub's VPN TUN.
   * - `'blocked_app'` (default): ProxyHub adds `clientId` to `VpnConfig.blockedApplications`.
   * - `'self_protect'`: Client protects its own underlay sockets (e.g. via HarmonyOS NDK `OH_NetConn_BindSocket`),
   *   allowing ProxyHub to skip `blockedApplications` updates and avoid VPN interface restarts.
   */
  bypassMode?: LoopBypassMode;
  /** Upstream proxy target when a route action is 'proxy'. */
  upstream?: UpstreamEndpoint;
  /** Initial CIDR routing rules contributed by this app. */
  routes?: RouteRuleInput[];
  /** Initial DNS servers and DNS hijacking/routing rules contributed by this app. */
  dns?: DnsPolicyInput;
  /** DATA_TRANSFER LiveView notification configuration (< 10 min refresh). */
  notification: LiveViewNotificationConfig;
  /**
   * Whether to start DATA_TRANSFER background task + LiveView refresh.
   * Default: true (required on Phone / standard Tablet).
   * Set to false on PC / Tablet PC Mode if the host app relies on a native system tray icon for keep-alive.
   */
  keepAliveEnabled?: boolean;
  /** Adaptive loopback traffic-floor settings (coupled with heartbeat frames). */
  trafficFloor?: TrafficFloorConfig;
  /** Opt-in continuousTaskSuspend listener. Default: false. */
  observeSuspend?: boolean;
  /** Auto-reconnect and re-register on unexpected disconnect. Default: true. */
  autoReconnect?: boolean;
  onStateChange?: (snapshot: ProxyHubClientSnapshot) => void;
  onEvent?: (event: ProxyHubClientEvent) => void;
}
