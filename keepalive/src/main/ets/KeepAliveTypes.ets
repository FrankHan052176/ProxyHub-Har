export interface KeepAliveErrorInfo {
  code: number;
  message: string;
}

export interface LiveViewNotificationConfig {
  /** Notification title displayed in the LiveView / downloadTemplate card. */
  title: string;
  /** Secondary label (mapped to downloadTemplate.data.fileName). */
  fileName: string;
  /**
   * Periodic refresh interval in milliseconds.
   * Must stay strictly below the 10-minute (600_000 ms) ANS LiveView timeout even under
   * screen-off timer coalescing (~2x stretch observed on HarmonyOS 7 tablets).
   * Default: 120_000 ms (2 minutes). Valid range: 15_000..300_000 ms.
   */
  refreshIntervalMs?: number;
}

export interface TrafficFloorConfig {
  /** Whether to enable adaptive deficit-only loopback keep-alive frames. Default: true. */
  enabled?: boolean;
  /**
   * Rolling traffic window in milliseconds (half of OS 60s CheckDataTransferSpeed window
   * so every arbitrary 60s OS window sees >=16,000 B even under ~35s screen-off timer stretch).
   * Default: 30_000 ms.
   */
  windowMs?: number;
  /**
   * Minimum TX+RX bytes per rolling window to stay safely above commercial HarmonyOS
   * CheckDataTransferSpeed threshold (16,000 B / 60s). Default: 18_432 B (18 KB / 30s).
   */
  minBytesPerWindow?: number;
  /** How often to evaluate traffic deficit and send at most one keep-alive frame. Default: 15_000 ms. */
  tickIntervalMs?: number;
  /** Single keep-alive payload size in bytes (echo round-trip counts ~2x). Default: 10_240 B. */
  chunkBytes?: number;
}

export interface ProxyKeepAliveConfig {
  /** Optional override; defaults to context.abilityInfo.bundleName. */
  bundleName?: string;
  /** Optional override; defaults to context.abilityInfo.name. */
  abilityName?: string;
  /**
   * Local ProxyHub loopback WebSocket endpoint (e.g. 'ws://127.0.0.1:33771').
   * Pass empty string '' if the host app manages its own ProxyHub socket and only uses
   * DATA_TRANSFER + LiveView refresh + reportBusinessBytes().
   */
  endpoint?: string;
  /** LiveView / progress notification configuration (required for DATA_TRANSFER). */
  notification: LiveViewNotificationConfig;
  /** Adaptive loopback traffic-floor configuration. */
  trafficFloor?: TrafficFloorConfig;
  /**
   * Opt-in listener for 'continuousTaskSuspend'.
   * Note: HarmonyOS changes first-fail handling from cancel to suspend when registered.
   * Default: false.
   */
  observeSuspend?: boolean;
  /** Automatically reconnect local WebSocket with bounded backoff if closed. Default: true. */
  autoReconnect?: boolean;
  /** Optional callback invoked whenever snapshot state changes. */
  onStateChange?: (snapshot: ProxyKeepAliveSnapshot) => void;
  /** Optional callback invoked on lifecycle / task / notification / channel events. */
  onEvent?: (event: ProxyKeepAliveEvent) => void;
}

export interface ProxyKeepAliveEvent {
  type: string;
  ts: number;
  message: string;
  code?: number;
  detail?: Record<string, string | number | boolean>;
}

export interface ProxyKeepAliveSnapshot {
  running: boolean;
  uid: number;
  taskId: number;
  notificationId: number;
  taskState: string;
  connected: boolean;
  endpoint: string;
  startedAtTs: number;
  elapsedSeconds: number;
  windowBytes: number;
  totalBusinessBytes: number;
  totalKeepAliveSentBytes: number;
  totalKeepAliveReceivedBytes: number;
  keepAliveEchoCount: number;
  uidRxBytes: number;
  uidTxBytes: number;
  uidStatsError: string;
  liveViewSupported: boolean | undefined;
  notificationPublishCount: number;
  notificationFailCount: number;
  lastNotificationTs: number;
  lastProgressValue: number;
  lastNotificationError: string;
  reconnectCount: number;
  lastEvent: string;
}

export function createInitialSnapshot(uid: number, endpoint: string): ProxyKeepAliveSnapshot {
  return {
    running: false,
    uid: uid,
    taskId: -1,
    notificationId: -1,
    taskState: 'idle',
    connected: false,
    endpoint: endpoint,
    startedAtTs: 0,
    elapsedSeconds: 0,
    windowBytes: 0,
    totalBusinessBytes: 0,
    totalKeepAliveSentBytes: 0,
    totalKeepAliveReceivedBytes: 0,
    keepAliveEchoCount: 0,
    uidRxBytes: -1,
    uidTxBytes: -1,
    uidStatsError: '',
    liveViewSupported: undefined,
    notificationPublishCount: 0,
    notificationFailCount: 0,
    lastNotificationTs: 0,
    lastProgressValue: 0,
    lastNotificationError: '',
    reconnectCount: 0,
    lastEvent: 'init'
  };
}
