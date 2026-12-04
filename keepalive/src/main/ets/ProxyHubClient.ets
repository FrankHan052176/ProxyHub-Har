import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import hilog from '@ohos.hilog';
import util from '@ohos.util';
import webSocket from '@ohos.net.webSocket';
import vtun from 'libproxyhub_vtun.so';
import {
  DEFAULT_HUB_BUNDLE_NAME,
  DiscoveredHubEndpoint,
  discoverProxyHubEndpoint
} from './EndpointDiscovery';
import { BackgroundTaskRunner, BackgroundTaskSnapshot } from './internal/BackgroundTaskRunner';
import {
  DnsPolicyInput,
  DnsRuleInput,
  KeepAliveOptions,
  L3TunConfig,
  L3TunSessionInfo,
  LoopBypassMode,
  PhysicalNetBearer,
  PhysicalNetInfo,
  PolicyPatch,
  ProtectSocketResult,
  ProtectStats,
  ProxyHubClientConfig,
  ProxyHubClientEvent,
  ProxyHubClientSnapshot,
  ResolveHostFamily,
  ResolveHostResult,
  RouteRuleInput,
  VirtualTunBridgeStats
} from './ProxyHubClientTypes';

const LOG_DOMAIN: number = 0x1235;
const LOG_TAG: string = 'ProxyHubClient';
const DEFAULT_PRIORITY: number = 50;
const DEFAULT_HEARTBEAT_INTERVAL_MS: number = 20000;
const DEFAULT_HEARTBEAT_TIMEOUT_MS: number = 75000;
const REGISTER_ACK_TIMEOUT_MS: number = 3000;
const REFRESH_PHYSICAL_NET_TIMEOUT_MS: number = 2000;
const HEARTBEAT_ACK_MAX_MISSED: number = 3;
const KEEPALIVE_RETRY_BACKOFF_MS: number[] = [2000, 5000, 15000, 30000];
const RECONNECT_BACKOFF_MS: number[] = [1000, 2000, 5000, 10000];
const MAX_ICON_BYTES: number = 65536;
const MAX_PONG_PAYLOAD_BYTES: number = 65536;
const ERR_NO_PHYSICAL_NET: number = -1001;
const ERR_INVALID_PARAM: number = 401;

interface PendingRegisterAck {
  seq: number;
  timer: number;
  resolve: () => void;
  reject: (err: Error) => void;
}

interface PendingPhysicalNetWaiter {
  seq: number;
  timer: number;
  resolve: (net: PhysicalNetInfo) => void;
  reject: (err: Error) => void;
}

export function formatProtectSocketResult(ok: boolean, netId: number, errorCode: number): ProtectSocketResult {
  if (ok) {
    return {
      ok: true,
      netId: netId,
      errorCode: 0,
      message: `ok (netId=${netId})`
    };
  }
  if (errorCode === ERR_NO_PHYSICAL_NET) {
    return {
      ok: false,
      netId: netId,
      errorCode: errorCode,
      message: '无可用物理网络（fail-closed，防止回环）'
    };
  }
  if (errorCode === ERR_INVALID_PARAM) {
    return {
      ok: false,
      netId: netId,
      errorCode: errorCode,
      message: '无效的 socketFd 参数'
    };
  }
  return {
    ok: false,
    netId: netId,
    errorCode: errorCode,
    message: `OH_NetConn_BindSocket 失败 (netId=${netId}, code=${errorCode})`
  };
}

export class ProxyHubClient {
  private readonly context: common.UIAbilityContext;
  private readonly config: ProxyHubClientConfig;
  private readonly clientId: string;
  private readonly displayName: string;
  private readonly iconBase64: string;
  private readonly manualEndpoint: string;
  private readonly hubBundleName: string;
  private readonly heartbeatIntervalMs: number;
  private readonly heartbeatTimeoutMs: number;
  private readonly autoReconnect: boolean;
  private readonly keepAliveEnabled: boolean;
  private readonly bgTask: BackgroundTaskRunner | undefined;

  private activeEndpoint: string = '';
  private discoveredVia: 'none' | 'manual' | 'datashare_direct' = 'none';
  private priority: number;
  private bypassMode: LoopBypassMode;
  private tunIp: string;
  private mtu: number;
  private respondIcmp: boolean;
  private inboundLocalProxy: boolean;
  private routes: RouteRuleInput[];
  private dnsServers: string[];
  private dnsRules: DnsRuleInput[];

  private client: webSocket.WebSocket | undefined = undefined;
  private running: boolean = false;
  private connected: boolean = false;
  private registered: boolean = false;
  private appForeground: boolean = true;
  private seq: number = 0;
  private heartbeatTimer: number = -1;
  private reconnectTimer: number = -1;
  private reconnectAttempts: number = 0;
  private keepAliveRetryTimer: number = -1;
  private keepAliveRetryAttempt: number = 0;
  private heartbeatSentCount: number = 0;
  private heartbeatAckCount: number = 0;
  private pendingHeartbeatAcks: number = 0;
  private heartbeatInFlight: boolean = false;
  private reRegisterInFlight: boolean = false;
  private lastAckMessage: string = '';
  private lastError: string = '';
  private opTail: Promise<void> = Promise.resolve();

  private l3TunFd: number = -1;
  private l3TunInfo: L3TunSessionInfo | undefined = undefined;
  private physicalNet: PhysicalNetInfo | undefined = undefined;
  private pendingRegisterAck: PendingRegisterAck | undefined = undefined;
  private pendingPhysicalNetWaiters: Map<number, PendingPhysicalNetWaiter> = new Map<number, PendingPhysicalNetWaiter>();
  private lastVtunTotalBytes: number = 0;
  private cachedPongLen: number = 0;
  private cachedPongPayload: string = '';

  constructor(context: common.UIAbilityContext, config?: ProxyHubClientConfig) {
    const cfg: ProxyHubClientConfig = config !== undefined ? config : {};
    this.context = context;
    this.config = cfg;
    this.clientId = cfg.clientId !== undefined && cfg.clientId.trim().length > 0
      ? cfg.clientId.trim() : context.abilityInfo.bundleName;
    this.displayName = cfg.displayName !== undefined && cfg.displayName.trim().length > 0
      ? cfg.displayName.trim() : this.clientId;
    this.iconBase64 = this.encodeIcon(cfg.iconBytes, cfg.iconBase64);
    this.priority = cfg.priority !== undefined && Number.isFinite(cfg.priority)
      ? Math.floor(cfg.priority) : DEFAULT_PRIORITY;
    this.bypassMode = cfg.bypassMode === 'blocked_app' ? 'blocked_app' : 'self_protect';
    this.manualEndpoint = cfg.endpoint !== undefined ? cfg.endpoint.trim() : '';
    this.hubBundleName = cfg.hubBundleName !== undefined && cfg.hubBundleName.trim().length > 0
      ? cfg.hubBundleName.trim() : DEFAULT_HUB_BUNDLE_NAME;
    this.activeEndpoint = this.manualEndpoint;
    this.discoveredVia = this.manualEndpoint.length > 0 ? 'manual' : 'none';
    this.heartbeatIntervalMs = cfg.heartbeatIntervalMs !== undefined
      ? Math.max(3000, Math.floor(cfg.heartbeatIntervalMs)) : DEFAULT_HEARTBEAT_INTERVAL_MS;
    this.heartbeatTimeoutMs = cfg.heartbeatTimeoutMs !== undefined
      ? Math.max(10000, Math.floor(cfg.heartbeatTimeoutMs)) : DEFAULT_HEARTBEAT_TIMEOUT_MS;
    this.autoReconnect = cfg.autoReconnect !== false;

    this.tunIp = cfg.tunIp !== undefined ? cfg.tunIp.trim() : '';
    this.mtu = cfg.mtu !== undefined && Number.isFinite(cfg.mtu) && cfg.mtu >= 576
      ? Math.min(9000, Math.floor(cfg.mtu)) : 1500;
    this.respondIcmp = cfg.respondIcmp !== false;
    this.inboundLocalProxy = cfg.inboundLocalProxy === true;
    this.routes = cfg.routes !== undefined ? this.cloneRoutes(cfg.routes) : [];
    this.dnsServers = cfg.dns !== undefined ? cfg.dns.servers.slice() : [];
    this.dnsRules = cfg.dns !== undefined ? this.cloneDnsRules(cfg.dns.rules) : [];

    const keepAliveOpt: KeepAliveOptions | undefined = this.resolveKeepAliveOptions(cfg.keepAlive);
    this.keepAliveEnabled = keepAliveOpt !== undefined;
    if (keepAliveOpt !== undefined) {
      this.bgTask = new BackgroundTaskRunner(context, {
        title: keepAliveOpt.title !== undefined && keepAliveOpt.title.trim().length > 0
          ? keepAliveOpt.title.trim() : `${this.displayName} 运行中`,
        subtitle: keepAliveOpt.subtitle !== undefined && keepAliveOpt.subtitle.trim().length > 0
          ? keepAliveOpt.subtitle.trim() : '已接入 ProxyHub',
        refreshIntervalMs: keepAliveOpt.refreshIntervalMs,
        observeSuspend: keepAliveOpt.observeSuspend === true,
        onEvent: (type: string, message: string, code: number, intentionalStop: boolean): void => {
          this.emit(`keepalive_${type}`, message, code);
          if (type === 'continuous_task_started') {
            this.clearKeepAliveRetryTimer();
            this.keepAliveRetryAttempt = 0;
          } else if (type === 'continuous_task_cancel') {
            if (!intentionalStop && this.running && this.keepAliveEnabled) {
              this.scheduleKeepAliveRetry();
            }
          }
        },
        onStateChange: (): void => {
          this.notifyState();
        }
      });
    } else {
      this.bgTask = undefined;
    }
  }

  getSnapshot(): ProxyHubClientSnapshot {
    const taskSnap: BackgroundTaskSnapshot | undefined = this.bgTask !== undefined
      ? this.bgTask.getSnapshot() : undefined;
    const vtunStats: VirtualTunBridgeStats = this.getVirtualTunStats();
    const activePort: number = vtunStats.remoteUdpPort > 0
      ? vtunStats.remoteUdpPort
      : (this.l3TunInfo !== undefined ? this.l3TunInfo.udpPort : 0);
    const activeToken: number = vtunStats.sessionToken > 0
      ? vtunStats.sessionToken
      : (this.l3TunInfo !== undefined ? this.l3TunInfo.sessionToken : 0);
    return {
      running: this.running,
      connected: this.connected,
      registered: this.registered,
      keepAliveEnabled: this.keepAliveEnabled,
      clientId: this.clientId,
      displayName: this.displayName,
      priority: this.priority,
      bypassMode: this.bypassMode,
      endpoint: this.activeEndpoint,
      discoveredVia: this.discoveredVia,
      taskState: taskSnap !== undefined ? taskSnap.taskState : 'disabled',
      notificationPublishCount: taskSnap !== undefined ? taskSnap.notificationPublishCount : 0,
      notificationFailCount: taskSnap !== undefined ? taskSnap.notificationFailCount : 0,
      heartbeatSentCount: this.heartbeatSentCount,
      heartbeatAckCount: this.heartbeatAckCount,
      routeCount: this.routes.length,
      dnsServerCount: this.dnsServers.length,
      dnsRuleCount: this.dnsRules.length,
      l3TunUdpPort: activePort,
      l3TunFd: this.l3TunFd,
      l3SessionToken: activeToken,
      physicalNetId: this.physicalNet !== undefined ? this.physicalNet.netId : 0,
      physicalNetBearer: this.physicalNet !== undefined ? this.physicalNet.bearer : 'none',
      physicalNetValidated: this.physicalNet !== undefined ? this.physicalNet.validated : false,
      physicalNetEpoch: this.physicalNet !== undefined ? this.physicalNet.epoch : 0,
      lastAckMessage: this.lastAckMessage,
      lastError: this.lastError
    };
  }

  /**
   * Opens the native VirtualTunBridge and returns a standard POSIX L3 TUN file descriptor (`int tunFd`)
   * bridged over 127.0.0.1 UDP to ProxyHub's TunEngine.
   */
  openVirtualTun(mtu?: number): number {
    const existing: VirtualTunBridgeStats = this.getVirtualTunStats();
    if (existing.active && existing.tunFd >= 0) {
      this.l3TunFd = existing.tunFd;
      return this.l3TunFd;
    }
    const targetMtu: number = mtu !== undefined && mtu >= 576
      ? Math.min(9000, Math.floor(mtu))
      : (this.mtu >= 576
        ? this.mtu
        : (this.l3TunInfo !== undefined && this.l3TunInfo.mtu >= 576 ? this.l3TunInfo.mtu : 1500));
    const res = vtun.openVirtualTun(targetMtu);
    if (res.tunFd < 0) {
      throw new Error(`openVirtualTun failed (mtu=${targetMtu})`);
    }
    this.l3TunFd = res.tunFd;
    this.lastVtunTotalBytes = 0;
    if (this.l3TunInfo !== undefined && this.l3TunInfo.udpPort > 0 && this.l3TunInfo.sessionToken !== 0) {
      vtun.rebindRemote(this.l3TunInfo.host, this.l3TunInfo.udpPort, this.l3TunInfo.sessionToken);
    }
    this.emit('virtual_tun_opened', `VirtualTunBridge 已就绪 fd=${this.l3TunFd} localUdp=${res.localUdpPort} mtu=${targetMtu}`, 0);
    return this.l3TunFd;
  }

  getVirtualTunFd(): number {
    return this.l3TunFd;
  }

  getL3TunSessionInfo(): L3TunSessionInfo | undefined {
    return this.l3TunInfo;
  }

  /** Returns the latest authoritative physical network pushed by ProxyHub. */
  getPhysicalNetwork(): PhysicalNetInfo | undefined {
    return this.physicalNet !== undefined ? this.clonePhysicalNet(this.physicalNet) : undefined;
  }

  /**
   * Synchronously binds `socketFd` to ProxyHub's authoritative physical network (`OH_NetConn_BindSocket`).
   * Fail-closed: returns `ok: false, errorCode: -1001` when no physical network is known.
   */
  protectSocket(socketFd: number): ProtectSocketResult {
    const raw = vtun.protectSocket(Math.floor(socketFd));
    return formatProtectSocketResult(raw.ok, raw.netId, raw.errorCode);
  }

  /**
   * Protects `socketFd` using the cached authoritative physical network ID; if binding fails due to a
   * mid-flight network handover or missing netId, requests an immediate refresh over the ProxyHub link
   * and retries once.
   */
  async protectSocketWithRefresh(
    socketFd: number,
    timeoutMs: number = REFRESH_PHYSICAL_NET_TIMEOUT_MS
  ): Promise<ProtectSocketResult> {
    const first: ProtectSocketResult = this.protectSocket(socketFd);
    if (first.ok || first.errorCode === ERR_INVALID_PARAM || !this.connected) {
      return first;
    }
    try {
      await this.refreshPhysicalNetwork(timeoutMs);
    } catch (_ignored) {
      return first;
    }
    return this.protectSocket(socketFd);
  }

  /** Returns native socket protector counters and currently cached physical netId. */
  getProtectStats(): ProtectStats {
    const raw = vtun.getProtectStats();
    return {
      physicalNetId: raw.physicalNetId,
      epoch: raw.epoch,
      okCount: raw.okCount,
      errCount: raw.errCount,
      lastErrorCode: raw.lastErrorCode
    };
  }

  /** Requests ProxyHub over the control link to synchronously re-query the OS physical default network. */
  async refreshPhysicalNetwork(timeoutMs: number = REFRESH_PHYSICAL_NET_TIMEOUT_MS): Promise<PhysicalNetInfo> {
    const ws: webSocket.WebSocket | undefined = this.client;
    if (ws === undefined || !this.connected) {
      throw new Error('未连接到 ProxyHub');
    }
    const clampedTimeout: number = Math.min(10000, Math.max(300, Math.floor(timeoutMs)));
    const reqSeq: number = this.nextSeq();
    return await new Promise<PhysicalNetInfo>((resolve, reject): void => {
      const timer: number = setTimeout((): void => {
        this.pendingPhysicalNetWaiters.delete(reqSeq);
        reject(new Error(`刷新物理网络超时 (${clampedTimeout}ms)`));
      }, clampedTimeout);
      this.pendingPhysicalNetWaiters.set(reqSeq, {
        seq: reqSeq,
        timer: timer,
        resolve: resolve,
        reject: reject
      });
      this.sendJson({
        'type': 'refresh_physical_net',
        'seq': reqSeq,
        'clientId': this.clientId
      }).catch((err: BusinessError): void => {
        const waiter: PendingPhysicalNetWaiter | undefined = this.pendingPhysicalNetWaiters.get(reqSeq);
        if (waiter !== undefined) {
          this.pendingPhysicalNetWaiters.delete(reqSeq);
          clearTimeout(waiter.timer);
          waiter.reject(err as Error);
        }
      });
    });
  }

  /**
   * Resolves a hostname on ProxyHub's authoritative physical network using HarmonyOS native DNS cache
   * (`OH_NetConn_GetAddrInfo` on a background worker thread; requires only `INTERNET` permission).
   */
  async resolveHostOnPhysicalNet(
    host: string,
    family: ResolveHostFamily = 'all'
  ): Promise<ResolveHostResult> {
    const cleanHost: string = host.trim();
    const famCode: number = family === 'ipv4' ? 1 : (family === 'ipv6' ? 2 : 0);
    const raw = await vtun.resolveHostOnPhysicalNet(cleanHost, famCode);
    let msg: string = 'ok';
    if (!raw.ok) {
      if (raw.errorCode === ERR_NO_PHYSICAL_NET) {
        msg = '无可用物理网络（fail-closed）';
      } else if (raw.errorCode === ERR_INVALID_PARAM) {
        msg = '无效域名参数';
      } else {
        msg = `物理网络 DNS 解析失败 (netId=${raw.netId}, code=${raw.errorCode})`;
      }
    }
    return {
      ok: raw.ok,
      netId: raw.netId,
      errorCode: raw.errorCode,
      addresses: raw.addresses.slice(),
      message: msg
    };
  }

  closeVirtualTun(closeClientFd: boolean = false): void {
    vtun.closeVirtualTun(closeClientFd);
    this.l3TunFd = -1;
    this.lastVtunTotalBytes = 0;
    this.notifyState();
  }

  getVirtualTunStats(): VirtualTunBridgeStats {
    const raw = vtun.getBridgeStats();
    return {
      active: raw.active,
      tunFd: raw.tunFd,
      localUdpPort: raw.localUdpPort,
      remoteUdpPort: raw.remoteUdpPort,
      sessionToken: raw.sessionToken,
      rxPackets: raw.rxPackets,
      txPackets: raw.txPackets,
      rxBytes: raw.rxBytes,
      txBytes: raw.txBytes
    };
  }

  /** Reports business bytes for optional background notification rate display. */
  reportBusinessBytes(bytes: number): void {
    if (!Number.isFinite(bytes) || bytes <= 0) {
      return;
    }
    this.recordTraffic(Math.floor(bytes));
  }

  start(): Promise<ProxyHubClientSnapshot> {
    return this.enqueue(async (): Promise<ProxyHubClientSnapshot> => {
      if (this.running) {
        return this.getSnapshot();
      }
      this.running = true;
      this.lastError = '';
      this.pendingHeartbeatAcks = 0;
      this.heartbeatInFlight = false;
      this.reRegisterInFlight = false;
      this.keepAliveRetryAttempt = 0;
      try {
        await this.connectAndRegister();
        this.startHeartbeatLoop();
        if (this.bgTask !== undefined) {
          try {
            await this.bgTask.ensureTask();
            this.bgTask.setConnected(true);
            this.sendClientStateFrame();
          } catch (kaErr) {
            const e: BusinessError = kaErr as BusinessError;
            const code: number = typeof e.code === 'number' ? e.code : -1;
            this.emit('keepalive_deferred', `后台任务暂未拉起 (${code}: ${e.message || String(kaErr)})，将在前台恢复`, code);
          }
        }
        this.emit('started', `已连接 ProxyHub (${this.activeEndpoint}, via=${this.discoveredVia}) 并注册策略`, 0);
        return this.getSnapshot();
      } catch (error) {
        const err: BusinessError = error as BusinessError;
        this.lastError = `${typeof err.code === 'number' ? err.code : -1}: ${err.message || String(error)}`;
        this.emit('start_failed', this.lastError, typeof err.code === 'number' ? err.code : -1);
        await this.cleanup(false, false);
        throw error as Error;
      }
    });
  }

  /** Call from host UIAbility.onBackground(). */
  onAppBackground(): void {
    this.appForeground = false;
    if (this.bgTask !== undefined) {
      this.bgTask.setBackgroundMode(true);
    }
    if (this.running && this.connected && this.keepAliveEnabled) {
      this.sendClientStateFrame();
    }
  }

  /** Call from host UIAbility.onForeground(). */
  onAppForeground(): void {
    this.appForeground = true;
    if (this.bgTask !== undefined) {
      this.bgTask.setBackgroundMode(false);
    }
    this.clearKeepAliveRetryTimer();
    this.keepAliveRetryAttempt = 0;
    if (this.running && this.bgTask !== undefined && this.bgTask.getSnapshot().taskState !== 'active') {
      this.bgTask.ensureTask().then((): void => {
        if (this.bgTask !== undefined) {
          this.bgTask.setConnected(this.connected);
        }
        this.sendClientStateFrame();
      }).catch((): void => {});
    } else if (this.running && this.connected && this.keepAliveEnabled) {
      this.sendClientStateFrame();
    }
    this.notifyState();
  }

  /** Incrementally updates only the fields provided in `patch`. */
  patchPolicy(patch: PolicyPatch): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      if (patch.routes !== undefined) {
        this.routes = this.cloneRoutes(patch.routes);
      }
      if (patch.dns !== undefined) {
        this.dnsServers = patch.dns.servers.slice();
        this.dnsRules = this.cloneDnsRules(patch.dns.rules);
      }
      if (patch.priority !== undefined && Number.isFinite(patch.priority)) {
        this.priority = Math.floor(patch.priority);
      }
      if (patch.tunIp !== undefined) {
        this.tunIp = patch.tunIp.trim();
      }
      if (patch.mtu !== undefined && Number.isFinite(patch.mtu) && patch.mtu >= 576) {
        this.mtu = Math.min(9000, Math.floor(patch.mtu));
      }
      if (patch.respondIcmp !== undefined) {
        this.respondIcmp = patch.respondIcmp;
      }
      if (patch.inboundLocalProxy !== undefined) {
        this.inboundLocalProxy = patch.inboundLocalProxy;
      }
      this.notifyState();
      if (this.connected) {
        await this.sendPolicyFrame('update_policy');
      }
    });
  }

  updatePolicy(
    routes: RouteRuleInput[],
    dns: DnsPolicyInput,
    priority?: number,
    l3Tun?: L3TunConfig
  ): Promise<void> {
    return this.patchPolicy({
      routes: routes,
      dns: dns,
      priority: priority,
      tunIp: l3Tun?.tunIp,
      mtu: l3Tun?.mtu,
      respondIcmp: l3Tun?.respondIcmp,
      inboundLocalProxy: l3Tun?.inboundLocalProxy
    });
  }

  upsertDnsRules(rules: DnsRuleInput[]): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      for (let i: number = 0; i < rules.length; i++) {
        const incoming: DnsRuleInput = this.cloneDnsRule(rules[i]);
        let replaced: boolean = false;
        for (let j: number = 0; j < this.dnsRules.length; j++) {
          if (this.dnsRules[j].id === incoming.id) {
            this.dnsRules[j] = incoming;
            replaced = true;
            break;
          }
        }
        if (!replaced) {
          this.dnsRules.push(incoming);
        }
      }
      this.notifyState();
      if (this.connected) {
        await this.sendJson({
          'type': 'upsert_dns_rules',
          'seq': this.nextSeq(),
          'clientId': this.clientId,
          'rules': this.serializeDnsRules(rules)
        });
      }
    });
  }

  removeDnsRules(ruleIds: string[]): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      const idSet: Set<string> = new Set<string>(ruleIds);
      const next: DnsRuleInput[] = [];
      for (let i: number = 0; i < this.dnsRules.length; i++) {
        if (!idSet.has(this.dnsRules[i].id)) {
          next.push(this.dnsRules[i]);
        }
      }
      this.dnsRules = next;
      this.notifyState();
      if (this.connected) {
        await this.sendJson({
          'type': 'remove_dns_rules',
          'seq': this.nextSeq(),
          'clientId': this.clientId,
          'ruleIds': ruleIds
        });
      }
    });
  }

  stop(closeClientTunFd: boolean = false): Promise<ProxyHubClientSnapshot> {
    return this.enqueue(async (): Promise<ProxyHubClientSnapshot> => {
      await this.cleanup(true, closeClientTunFd);
      this.emit('stopped', '已主动断开 ProxyHub 并撤回策略', 0);
      return this.getSnapshot();
    });
  }

  private resolveKeepAliveOptions(raw: boolean | KeepAliveOptions | undefined): KeepAliveOptions | undefined {
    if (raw === undefined || raw === false) {
      return undefined;
    }
    if (raw === true) {
      return { enabled: true };
    }
    if (raw.enabled === false) {
      return undefined;
    }
    return raw;
  }

  private async cleanup(sendUnregister: boolean, closeClientTunFd: boolean): Promise<void> {
    this.running = false;
    this.clearTimers();
    this.rejectPendingWaiters(new Error('客户端已停止'));
    if (sendUnregister && this.connected && this.client !== undefined) {
      try {
        await this.sendJson({
          'type': 'unregister',
          'seq': this.nextSeq(),
          'clientId': this.clientId
        });
      } catch (_ignored) {
      }
    }
    await this.closeSocket();
    this.closeVirtualTun(closeClientTunFd);
    this.l3TunInfo = undefined;
    this.physicalNet = undefined;
    vtun.setPhysicalNet(0, 0);
    this.registered = false;
    this.reRegisterInFlight = false;
    this.heartbeatInFlight = false;
    this.cachedPongLen = 0;
    this.cachedPongPayload = '';
    if (this.bgTask !== undefined) {
      this.bgTask.setConnected(false);
      await this.bgTask.stop();
    }
    this.notifyState();
  }

  private async resolveEndpoint(): Promise<string> {
    if (this.manualEndpoint.length > 0) {
      this.activeEndpoint = this.manualEndpoint;
      this.discoveredVia = 'manual';
      return this.activeEndpoint;
    }
    const found: DiscoveredHubEndpoint = await discoverProxyHubEndpoint({
      hubBundleName: this.hubBundleName
    });
    this.activeEndpoint = found.wsUrl;
    this.discoveredVia = found.via;
    this.emit('endpoint_discovered', `通过 DataShare 发现端口 ${found.port} (${found.wsUrl})`, 0);
    return this.activeEndpoint;
  }

  private async connectAndRegister(): Promise<void> {
    await this.closeSocket();
    const targetUrl: string = await this.resolveEndpoint();
    const ws: webSocket.WebSocket = webSocket.createWebSocket();
    this.client = ws;

    await new Promise<void>((resolve, reject): void => {
      let settled: boolean = false;
      ws.on('open', (error: BusinessError): void => {
        if (this.client !== ws) {
          if (!settled) {
            settled = true;
            reject(new Error('连接已被替换'));
          }
          return;
        }
        if (error) {
          if (!settled) {
            settled = true;
            reject(error);
          }
          return;
        }
        this.connected = true;
        this.reconnectAttempts = 0;
        this.pendingHeartbeatAcks = 0;
        if (this.bgTask !== undefined) {
          this.bgTask.setConnected(true);
        }
        this.notifyState();
        if (!settled) {
          settled = true;
          resolve();
        }
      });

      ws.on('message', (error: BusinessError, data: string | ArrayBuffer): void => {
        if (this.client !== ws || !this.running) {
          return;
        }
        if (error) {
          this.lastError = `${error.code}: ${error.message}`;
          this.emit('receive_error', this.lastError, error.code);
          return;
        }
        const raw: string = typeof data === 'string' ? data : '';
        const bytes: number = typeof data === 'string' ? raw.length : data.byteLength;
        this.recordTraffic(bytes);
        if (raw.length > 0 && raw.charCodeAt(0) === 123) {
          this.handleServerMessage(raw);
        }
      });

      ws.on('close', (error: BusinessError, reason: webSocket.CloseResult): void => {
        if (this.client !== ws) {
          return;
        }
        this.client = undefined;
        this.connected = false;
        this.registered = false;
        this.pendingHeartbeatAcks = 0;
        this.reRegisterInFlight = false;
        this.rejectPendingWaiters(new Error(`连接断开(${reason.code})`));
        if (this.bgTask !== undefined) {
          this.bgTask.setConnected(false);
        }
        this.notifyState();
        if (!settled) {
          settled = true;
          reject(error ? error : new Error(`握手前连接关闭(${reason.code})`));
        }
        this.emit('disconnected', `连接断开 code=${reason.code} ${reason.reason}`, reason.code);
        if (this.running && this.autoReconnect) {
          this.scheduleReconnect();
        }
      });

      ws.on('error', (error: BusinessError): void => {
        if (this.client !== ws) {
          return;
        }
        this.lastError = `${error.code}: ${error.message}`;
        this.emit('socket_error', this.lastError, error.code);
        if (!settled) {
          settled = true;
          reject(error);
        }
      });

      ws.connect(targetUrl, { proxy: 'no-proxy', pingInterval: 0 }).then((accepted: boolean): void => {
        if (!accepted && !settled) {
          settled = true;
          reject(new Error('WebSocket.connect 返回 false'));
        }
      }, (error: BusinessError): void => {
        if (!settled) {
          settled = true;
          reject(error);
        }
      });
    });

    await this.sendRegisterAndAwaitAck();
  }

  private async sendRegisterAndAwaitAck(): Promise<void> {
    this.clearPendingRegisterAck(new Error('注册请求已被替换'));
    const regSeq: number = this.nextSeq();
    const ackPromise: Promise<void> = new Promise<void>((resolve, reject): void => {
      const timer: number = setTimeout((): void => {
        if (this.pendingRegisterAck !== undefined && this.pendingRegisterAck.seq === regSeq) {
          this.pendingRegisterAck = undefined;
          reject(new Error(`注册响应超时 (${REGISTER_ACK_TIMEOUT_MS}ms)`));
        }
      }, REGISTER_ACK_TIMEOUT_MS);
      this.pendingRegisterAck = {
        seq: regSeq,
        timer: timer,
        resolve: resolve,
        reject: reject
      };
    });

    try {
      await this.sendPolicyFrame('register', regSeq);
    } catch (err) {
      this.clearPendingRegisterAck(err as Error);
      throw err as Error;
    }
    await ackPromise;
  }

  private clearPendingRegisterAck(err?: Error): void {
    const pending: PendingRegisterAck | undefined = this.pendingRegisterAck;
    if (pending === undefined) {
      return;
    }
    this.pendingRegisterAck = undefined;
    clearTimeout(pending.timer);
    if (err !== undefined) {
      pending.reject(err);
    } else {
      pending.resolve();
    }
  }

  private rejectPendingWaiters(err: Error): void {
    this.clearPendingRegisterAck(err);
    if (this.pendingPhysicalNetWaiters.size > 0) {
      const waiters: PendingPhysicalNetWaiter[] = [];
      this.pendingPhysicalNetWaiters.forEach((w: PendingPhysicalNetWaiter): void => {
        waiters.push(w);
      });
      this.pendingPhysicalNetWaiters.clear();
      for (let i: number = 0; i < waiters.length; i++) {
        clearTimeout(waiters[i].timer);
        waiters[i].reject(err);
      }
    }
  }

  private handleServerMessage(raw: string): void {
    // Fast path for server-initiated link ping frames: respond with requested pong size without JSON.parse churn.
    if (raw.startsWith('{"type":"ping"')) {
      this.handleServerPing(raw);
      return;
    }

    try {
      const msg: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const type: string = typeof msg['type'] === 'string' ? msg['type'] as string : '';
      const message: string = typeof msg['message'] === 'string' ? msg['message'] as string : type;
      const msgSeq: number = typeof msg['seq'] === 'number' && Number.isFinite(msg['seq'] as number)
        ? Math.floor(msg['seq'] as number) : 0;
      if (type === 'ping') {
        this.handleServerPing(raw);
        return;
      }
      if (type === 'register_ack' || type === 'policy_ack' || type === 'update_policy_ack') {
        const rawBypass: string = typeof msg['bypassMode'] === 'string' ? (msg['bypassMode'] as string) : '';
        if (rawBypass === 'self_protect') {
          this.bypassMode = 'self_protect';
        } else if (rawBypass === 'blocked_app') {
          this.bypassMode = 'blocked_app';
        }
        this.registered = true;
        if (type === 'register_ack') {
          this.pendingHeartbeatAcks = 0;
        }
        this.lastAckMessage = message;
        this.emit(type, message, 0);
        const l3Info: L3TunSessionInfo | undefined = this.parseL3TunInfo(msg['l3Tun']);
        if (l3Info !== undefined) {
          this.applyL3TunInfo(l3Info);
        }
        const netInfo: PhysicalNetInfo | undefined = this.parsePhysicalNetInfo(msg['physicalNet']);
        if (netInfo !== undefined) {
          this.applyPhysicalNetInfo(netInfo, type);
        }
        if (type === 'register_ack' && this.pendingRegisterAck !== undefined) {
          if (msgSeq === 0 || msgSeq === this.pendingRegisterAck.seq) {
            this.clearPendingRegisterAck();
          }
        }
      } else if (type === 'l3_tun_ready') {
        const l3Info: L3TunSessionInfo | undefined = this.parseL3TunInfo(msg['l3Tun']);
        if (l3Info !== undefined) {
          this.applyL3TunInfo(l3Info);
        }
      } else if (type === 'network_changed') {
        const netInfo: PhysicalNetInfo | undefined = this.parsePhysicalNetInfo(msg['physicalNet']);
        if (netInfo !== undefined) {
          this.applyPhysicalNetInfo(netInfo, 'network_changed');
        }
      } else if (type === 'physical_net_ack') {
        const netInfo: PhysicalNetInfo | undefined = this.parsePhysicalNetInfo(msg['physicalNet']);
        if (netInfo !== undefined) {
          this.applyPhysicalNetInfo(netInfo, 'physical_net_ack');
          this.resolvePhysicalNetWaiters(msgSeq, netInfo);
        }
      } else if (type === 'heartbeat_ack') {
        this.pendingHeartbeatAcks = 0;
        this.heartbeatAckCount += 1;
        this.lastAckMessage = message;
        const l3Info: L3TunSessionInfo | undefined = this.parseL3TunInfo(msg['l3Tun']);
        if (l3Info !== undefined) {
          const vtunStats: VirtualTunBridgeStats = this.getVirtualTunStats();
          const infoChanged: boolean = this.l3TunInfo === undefined ||
            this.l3TunInfo.udpPort !== l3Info.udpPort ||
            this.l3TunInfo.sessionToken !== l3Info.sessionToken ||
            this.l3TunInfo.host !== l3Info.host;
          const bridgeMismatch: boolean = vtunStats.active &&
            (vtunStats.remoteUdpPort !== l3Info.udpPort || vtunStats.sessionToken !== l3Info.sessionToken);
          if (infoChanged || bridgeMismatch) {
            this.applyL3TunInfo(l3Info);
          }
        }
        const netInfo: PhysicalNetInfo | undefined = this.parsePhysicalNetInfo(msg['physicalNet']);
        if (netInfo !== undefined) {
          this.applyPhysicalNetInfo(netInfo, 'heartbeat_ack');
        }
        if (this.appForeground) {
          this.notifyState();
        }
      } else if (type === 'error') {
        const code: string = typeof msg['code'] === 'string' ? (msg['code'] as string) : '';
        this.lastError = message;
        this.emit('hub_error', message, -1);
        if (this.pendingRegisterAck !== undefined &&
            (msgSeq === this.pendingRegisterAck.seq || code === 'UNSUPPORTED_MODE')) {
          this.clearPendingRegisterAck(new Error(message));
        }
        if (msgSeq > 0) {
          const netWaiter: PendingPhysicalNetWaiter | undefined = this.pendingPhysicalNetWaiters.get(msgSeq);
          if (netWaiter !== undefined) {
            this.pendingPhysicalNetWaiters.delete(msgSeq);
            clearTimeout(netWaiter.timer);
            netWaiter.reject(new Error(message));
          }
        }
        const isLeaseError: boolean = code === 'LEASE_EXPIRED' ||
          code === 'NOT_REGISTERED' ||
          message.indexOf('租约已过期') >= 0 ||
          message.indexOf('未注册') >= 0;
        if (isLeaseError && this.running) {
          this.registered = false;
          this.emit('lease_expired', `控制面返回 ${code.length > 0 ? code : message}，立即自动重新注册`, -1);
          this.triggerAutoReRegister();
        }
      }
    } catch (_ignored) {
    }
  }

  private handleServerPing(raw: string): void {
    const ws: webSocket.WebSocket | undefined = this.client;
    if (ws === undefined || !this.connected) {
      return;
    }
    const seqVal: number = this.extractJsonUintField(raw, '"seq":', 256);
    const seq: number = seqVal >= 0 ? seqVal : 0;
    let replySize: number = this.extractJsonUintField(raw, '"echoSize":', 256);
    if (replySize < 0) {
      replySize = this.measureStringFieldLen(raw, '"data":"');
    }
    if (replySize < 0) {
      replySize = 0;
    } else if (replySize > MAX_PONG_PAYLOAD_BYTES) {
      replySize = MAX_PONG_PAYLOAD_BYTES;
    }
    const reply: string = replySize > 0
      ? `{"type":"pong","seq":${seq},"data":"${this.getPongPayload(replySize)}"}`
      : `{"type":"pong","seq":${seq}}`;
    ws.send(reply).then((ok: boolean): void => {
      if (ok) {
        this.recordTraffic(reply.length);
      }
    }).catch((): void => {});
  }

  private getPongPayload(size: number): string {
    if (size <= 0) {
      return '';
    }
    if (size === this.cachedPongLen && this.cachedPongPayload.length === size) {
      return this.cachedPongPayload;
    }
    const next: string = '0'.repeat(size);
    this.cachedPongLen = size;
    this.cachedPongPayload = next;
    return next;
  }

  private extractJsonUintField(raw: string, keyWithColon: string, maxScanLen: number): number {
    const idx: number = raw.indexOf(keyWithColon);
    if (idx < 0 || idx >= maxScanLen) {
      return -1;
    }
    let pos: number = idx + keyWithColon.length;
    while (pos < raw.length && raw.charCodeAt(pos) === 32) {
      pos += 1;
    }
    let end: number = pos;
    while (end < raw.length) {
      const ch: number = raw.charCodeAt(end);
      if (ch < 48 || ch > 57) {
        break;
      }
      end += 1;
    }
    if (end <= pos) {
      return -1;
    }
    const parsed: number = Number(raw.substring(pos, end));
    return Number.isFinite(parsed) ? Math.floor(parsed) : -1;
  }

  private measureStringFieldLen(raw: string, keyPrefix: string): number {
    const idx: number = raw.indexOf(keyPrefix);
    if (idx < 0) {
      return -1;
    }
    const start: number = idx + keyPrefix.length;
    const end: number = raw.indexOf('"', start);
    if (end < start) {
      return -1;
    }
    return end - start;
  }

  private parseL3TunInfo(obj: Object | undefined): L3TunSessionInfo | undefined {
    if (obj === undefined || obj === null || typeof obj !== 'object') {
      return undefined;
    }
    const rec: Record<string, Object> = obj as Record<string, Object>;
    const udpPortRaw: Object = rec['udpPort'];
    const tokenRaw: Object = rec['sessionToken'];
    const udpPort: number = typeof udpPortRaw === 'number' ? Math.floor(udpPortRaw) : 0;
    const sessionToken: number = typeof tokenRaw === 'number' ? (Math.floor(tokenRaw) >>> 0) : 0;
    if (udpPort <= 0 || udpPort > 65535 || sessionToken === 0) {
      return undefined;
    }
    const host: string = typeof rec['host'] === 'string' && (rec['host'] as string).length > 0
      ? (rec['host'] as string) : '127.0.0.1';
    const hubTunIp: string = typeof rec['hubTunIp'] === 'string' ? (rec['hubTunIp'] as string) : '';
    const clientTunIp: string = typeof rec['clientTunIp'] === 'string' ? (rec['clientTunIp'] as string) : '';
    const mtu: number = typeof rec['mtu'] === 'number' && (rec['mtu'] as number) > 0
      ? Math.floor(rec['mtu'] as number) : 1500;
    return {
      host: host,
      udpPort: udpPort,
      sessionToken: sessionToken,
      hubTunIp: hubTunIp,
      clientTunIp: clientTunIp,
      mtu: mtu
    };
  }

  private applyL3TunInfo(info: L3TunSessionInfo): void {
    this.l3TunInfo = info;
    const stats: VirtualTunBridgeStats = this.getVirtualTunStats();
    let rebound: boolean = false;
    if (stats.active && stats.tunFd >= 0) {
      rebound = vtun.rebindRemote(info.host, info.udpPort, info.sessionToken);
    }
    this.emit(
      'l3_tun_ready',
      `L3 TUN 就绪 ${info.host}:${info.udpPort} token=${info.sessionToken} clientIp=${info.clientTunIp} hubIp=${info.hubTunIp} mtu=${info.mtu} rebound=${rebound}`,
      0
    );
  }

  private parsePhysicalNetInfo(obj: Object | undefined): PhysicalNetInfo | undefined {
    if (obj === undefined || obj === null || typeof obj !== 'object') {
      return undefined;
    }
    const rec: Record<string, Object> = obj as Record<string, Object>;
    const rawNetId: Object | undefined = rec['netId'];
    const netId: number = typeof rawNetId === 'number' && Number.isFinite(rawNetId as number)
      ? Math.max(0, Math.floor(rawNetId as number)) : 0;
    const rawBearer: string = typeof rec['bearer'] === 'string' ? (rec['bearer'] as string) : 'none';
    const bearer: PhysicalNetBearer = this.normalizeBearer(rawBearer);
    const validated: boolean = rec['validated'] === true;
    const interfaceName: string = typeof rec['interfaceName'] === 'string' ? (rec['interfaceName'] as string) : '';
    const dnsServers: string[] = [];
    if (Array.isArray(rec['dnsServers'])) {
      const rawList: Object[] = rec['dnsServers'] as Object[];
      for (let i: number = 0; i < rawList.length; i++) {
        if (typeof rawList[i] === 'string' && (rawList[i] as string).trim().length > 0) {
          dnsServers.push((rawList[i] as string).trim());
        }
      }
    }
    const rawEpoch: Object | undefined = rec['epoch'];
    const epoch: number = typeof rawEpoch === 'number' && Number.isFinite(rawEpoch as number) && (rawEpoch as number) >= 0
      ? Math.floor(rawEpoch as number) : 0;
    const rawTs: Object | undefined = rec['updatedAtMs'];
    const updatedAtMs: number = typeof rawTs === 'number' && Number.isFinite(rawTs as number) && (rawTs as number) > 0
      ? Math.floor(rawTs as number) : Date.now();
    return {
      netId: netId,
      bearer: bearer,
      validated: validated,
      interfaceName: interfaceName,
      dnsServers: dnsServers,
      epoch: epoch,
      updatedAtMs: updatedAtMs
    };
  }

  private normalizeBearer(raw: string): PhysicalNetBearer {
    if (raw === 'wifi' || raw === 'cellular' || raw === 'ethernet' || raw === 'bluetooth' || raw === 'other') {
      return raw;
    }
    return 'none';
  }

  private applyPhysicalNetInfo(info: PhysicalNetInfo, source: string): void {
    vtun.setPhysicalNet(info.netId, info.epoch);
    const prev: PhysicalNetInfo | undefined = this.physicalNet;
    const changed: boolean = prev === undefined ||
      prev.netId !== info.netId ||
      prev.bearer !== info.bearer ||
      prev.validated !== info.validated ||
      prev.interfaceName !== info.interfaceName ||
      prev.epoch !== info.epoch ||
      !this.stringArraysEqual(prev.dnsServers, info.dnsServers);
    this.physicalNet = this.clonePhysicalNet(info);
    if (!changed) {
      return;
    }
    this.emit(
      'network_changed',
      `物理网络同步 (${source}): netId=${info.netId} bearer=${info.bearer} validated=${info.validated} epoch=${info.epoch}`,
      0
    );
    if (this.config.onNetworkChange !== undefined) {
      try {
        this.config.onNetworkChange(
          this.clonePhysicalNet(info),
          prev !== undefined ? this.clonePhysicalNet(prev) : undefined
        );
      } catch (_ignored) {
      }
    }
  }

  private resolvePhysicalNetWaiters(seq: number, info: PhysicalNetInfo): void {
    if (seq > 0) {
      const waiter: PendingPhysicalNetWaiter | undefined = this.pendingPhysicalNetWaiters.get(seq);
      if (waiter !== undefined) {
        this.pendingPhysicalNetWaiters.delete(seq);
        clearTimeout(waiter.timer);
        waiter.resolve(this.clonePhysicalNet(info));
        return;
      }
    }
    if (this.pendingPhysicalNetWaiters.size > 0) {
      const all: PendingPhysicalNetWaiter[] = [];
      this.pendingPhysicalNetWaiters.forEach((w: PendingPhysicalNetWaiter): void => {
        all.push(w);
      });
      this.pendingPhysicalNetWaiters.clear();
      for (let i: number = 0; i < all.length; i++) {
        clearTimeout(all[i].timer);
        all[i].resolve(this.clonePhysicalNet(info));
      }
    }
  }

  private clonePhysicalNet(info: PhysicalNetInfo): PhysicalNetInfo {
    return {
      netId: info.netId,
      bearer: info.bearer,
      validated: info.validated,
      interfaceName: info.interfaceName,
      dnsServers: info.dnsServers.slice(),
      epoch: info.epoch,
      updatedAtMs: info.updatedAtMs
    };
  }

  private stringArraysEqual(a: string[], b: string[]): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i: number = 0; i < a.length; i++) {
      if (a[i] !== b[i]) {
        return false;
      }
    }
    return true;
  }

  private startHeartbeatLoop(): void {
    if (this.heartbeatTimer !== -1) {
      clearInterval(this.heartbeatTimer);
    }
    this.heartbeatTimer = setInterval((): void => {
      this.triggerHeartbeatTick();
    }, this.heartbeatIntervalMs);
  }

  private triggerHeartbeatTick(): void {
    this.sendHeartbeatTick().catch((err: BusinessError): void => {
      const code: number = typeof err.code === 'number' ? err.code : -1;
      this.lastError = `${code}: ${err.message || String(err)}`;
      this.emit('heartbeat_failed', this.lastError, code);
    });
  }

  private async sendHeartbeatTick(): Promise<void> {
    if (!this.running) {
      return;
    }
    if (this.bgTask !== undefined) {
      const snap: BackgroundTaskSnapshot = this.bgTask.getSnapshot();
      const refreshMs: number = this.bgTask.getRefreshIntervalMs();
      if (snap.taskState === 'active' && snap.lastNotificationTs > 0 &&
          (Date.now() - snap.lastNotificationTs) >= refreshMs) {
        this.bgTask.refreshNotificationNow().catch((): void => {});
      }
    }
    if (!this.connected || this.client === undefined || this.heartbeatInFlight) {
      return;
    }
    if (this.pendingHeartbeatAcks >= HEARTBEAT_ACK_MAX_MISSED) {
      const missed: number = this.pendingHeartbeatAcks;
      this.emit('heartbeat_timeout', `连续 ${missed} 次心跳未收到 ACK，主动断开并重连`, -1);
      await this.forceReconnectAfterFailure();
      return;
    }

    this.heartbeatInFlight = true;
    try {
      const vtunStats: VirtualTunBridgeStats = this.getVirtualTunStats();
      if (vtunStats.active) {
        const totalBytes: number = vtunStats.rxBytes + vtunStats.txBytes;
        if (totalBytes > this.lastVtunTotalBytes) {
          this.recordTraffic(totalBytes - this.lastVtunTotalBytes);
          this.lastVtunTotalBytes = totalBytes;
        } else if (totalBytes < this.lastVtunTotalBytes) {
          this.lastVtunTotalBytes = totalBytes;
          if (totalBytes > 0) {
            this.recordTraffic(totalBytes);
          }
        }
      }

      const payload: Record<string, Object> = {
        'type': 'heartbeat',
        'seq': this.nextSeq(),
        'clientId': this.clientId,
        'ts': Date.now()
      };
      this.pendingHeartbeatAcks += 1;
      await this.sendJson(payload);
      this.heartbeatSentCount += 1;
    } catch (err) {
      const bErr: BusinessError = err as BusinessError;
      const code: number = typeof bErr.code === 'number' ? bErr.code : -1;
      this.lastError = `${code}: ${bErr.message || String(err)}`;
      this.emit('heartbeat_failed', this.lastError, code);
      if (this.running) {
        await this.forceReconnectAfterFailure();
      }
    } finally {
      this.heartbeatInFlight = false;
    }
  }

  private sendClientStateFrame(): void {
    if (!this.running || !this.connected || this.client === undefined) {
      return;
    }
    const taskActive: boolean = this.bgTask !== undefined && this.bgTask.getSnapshot().taskState === 'active';
    this.sendJson({
      'type': 'client_state',
      'seq': this.nextSeq(),
      'clientId': this.clientId,
      'foreground': this.appForeground,
      'keepAlive': this.keepAliveEnabled,
      'taskActive': taskActive
    }).catch((): void => {});
  }

  private async sendPolicyFrame(frameType: string, explicitSeq?: number): Promise<void> {
    const l3TunObj: Record<string, Object> = {
      'type': 'l3_tun',
      'mtu': this.mtu,
      'respondIcmp': this.respondIcmp,
      'inboundLocalProxy': this.inboundLocalProxy
    };
    if (this.tunIp.length > 0) {
      l3TunObj['tunIp'] = this.tunIp;
    }

    const dnsObj: Record<string, Object> = {
      'servers': this.dnsServers.slice(),
      'rules': this.serializeDnsRules(this.dnsRules)
    };
    await this.sendJson({
      'type': frameType,
      'seq': explicitSeq !== undefined ? explicitSeq : this.nextSeq(),
      'clientId': this.clientId,
      'displayName': this.displayName,
      'iconBase64': this.iconBase64,
      'priority': this.priority,
      'bypassMode': this.bypassMode,
      'keepAlive': this.keepAliveEnabled,
      'foreground': this.appForeground,
      'heartbeatTimeoutMs': this.heartbeatTimeoutMs,
      'l3Tun': l3TunObj,
      'upstream': l3TunObj,
      'routes': this.serializeRoutes(this.routes),
      'dns': dnsObj
    });
  }

  private encodeIcon(iconBytes?: Uint8Array | ArrayBuffer, fallbackBase64?: string): string {
    if (iconBytes !== undefined) {
      const raw: Uint8Array = iconBytes instanceof Uint8Array ? iconBytes : new Uint8Array(iconBytes);
      if (raw.byteLength > 0 && raw.byteLength <= MAX_ICON_BYTES) {
        try {
          const helper: util.Base64Helper = new util.Base64Helper();
          return helper.encodeToStringSync(raw);
        } catch (error) {
          hilog.warn(LOG_DOMAIN, LOG_TAG, 'encodeIcon failed %{public}s', String(error));
        }
      } else if (raw.byteLength > MAX_ICON_BYTES) {
        hilog.warn(LOG_DOMAIN, LOG_TAG, 'iconBytes too large (%{public}d > %{public}d), skipped', raw.byteLength, MAX_ICON_BYTES);
      }
    }
    if (fallbackBase64 !== undefined) {
      const trimmed: string = fallbackBase64.trim();
      if (trimmed.length > 0 && trimmed.length <= MAX_ICON_BYTES * 2) {
        return trimmed;
      }
    }
    return '';
  }

  private async sendJson(payload: Record<string, Object>): Promise<void> {
    const ws: webSocket.WebSocket | undefined = this.client;
    if (ws === undefined || !this.connected) {
      throw new Error('未连接到 ProxyHub');
    }
    const text: string = JSON.stringify(payload);
    const ok: boolean = await ws.send(text);
    if (!ok) {
      throw new Error('WebSocket.send 返回 false');
    }
    this.recordTraffic(text.length);
  }

  private scheduleReconnect(): void {
    if (!this.running || this.reconnectTimer !== -1) {
      return;
    }
    const idx: number = Math.min(this.reconnectAttempts, RECONNECT_BACKOFF_MS.length - 1);
    const delay: number = RECONNECT_BACKOFF_MS[idx];
    this.reconnectAttempts += 1;
    this.reconnectTimer = setTimeout((): void => {
      this.reconnectTimer = -1;
      if (!this.running || this.connected) {
        return;
      }
      this.connectAndRegister().catch((err: BusinessError): void => {
        this.lastError = `${typeof err.code === 'number' ? err.code : -1}: ${err.message || String(err)}`;
        this.emit('reconnect_failed', this.lastError, typeof err.code === 'number' ? err.code : -1);
        if (this.running && this.autoReconnect) {
          this.scheduleReconnect();
        }
      });
    }, delay);
  }

  private triggerAutoReRegister(): void {
    if (!this.running || this.reRegisterInFlight) {
      return;
    }
    this.reRegisterInFlight = true;
    const op: Promise<void> = (this.connected && this.client !== undefined)
      ? this.sendPolicyFrame('register')
      : Promise.reject(new Error('WebSocket 未连接'));
    op.then((): void => {
      this.reRegisterInFlight = false;
    }).catch((err: BusinessError): void => {
      this.reRegisterInFlight = false;
      const code: number = typeof err.code === 'number' ? err.code : -1;
      this.lastError = `${code}: ${err.message || String(err)}`;
      this.emit('reregister_failed', this.lastError, code);
      this.forceReconnectAfterFailure().catch((): void => {});
    });
  }

  private async forceReconnectAfterFailure(): Promise<void> {
    await this.closeSocket();
    this.registered = false;
    this.pendingHeartbeatAcks = 0;
    if (this.bgTask !== undefined) {
      this.bgTask.setConnected(false);
    }
    this.notifyState();
    if (this.running && this.autoReconnect) {
      this.scheduleReconnect();
    }
  }

  private scheduleKeepAliveRetry(): void {
    if (!this.running || this.bgTask === undefined || this.keepAliveRetryTimer !== -1) {
      return;
    }
    if (this.keepAliveRetryAttempt >= KEEPALIVE_RETRY_BACKOFF_MS.length) {
      this.emit(
        'keepalive_recovery_exhausted',
        `后台任务恢复重试已达上限（${this.keepAliveRetryAttempt} 次），将在前台自动补申`,
        -1
      );
      return;
    }
    const delayMs: number = KEEPALIVE_RETRY_BACKOFF_MS[this.keepAliveRetryAttempt];
    const attemptNum: number = this.keepAliveRetryAttempt + 1;
    this.keepAliveRetryAttempt = attemptNum;
    this.keepAliveRetryTimer = setTimeout((): void => {
      this.keepAliveRetryTimer = -1;
      if (!this.running || this.bgTask === undefined) {
        return;
      }
      if (this.bgTask.getSnapshot().taskState === 'active') {
        this.keepAliveRetryAttempt = 0;
        return;
      }
      this.bgTask.ensureTask().then((): void => {
        if (!this.running || this.bgTask === undefined) {
          return;
        }
        this.bgTask.setConnected(this.connected);
        this.keepAliveRetryAttempt = 0;
        this.clearKeepAliveRetryTimer();
        this.emit('keepalive_recovered', `后台任务自动恢复成功（第 ${attemptNum} 次尝试）`, 0);
        this.sendClientStateFrame();
      }).catch((err: BusinessError): void => {
        const code: number = typeof err.code === 'number' ? err.code : -1;
        const msg: string = typeof err.message === 'string' ? err.message : String(err);
        this.emit(
          'keepalive_retry_failed',
          `后台任务恢复失败（第 ${attemptNum}/${KEEPALIVE_RETRY_BACKOFF_MS.length} 次）: ${code} ${msg}`,
          code
        );
        if (this.running && this.bgTask !== undefined) {
          this.scheduleKeepAliveRetry();
        }
      });
    }, delayMs);
  }

  private clearKeepAliveRetryTimer(): void {
    if (this.keepAliveRetryTimer !== -1) {
      clearTimeout(this.keepAliveRetryTimer);
      this.keepAliveRetryTimer = -1;
    }
  }

  private async closeSocket(): Promise<void> {
    const ws: webSocket.WebSocket | undefined = this.client;
    this.pendingHeartbeatAcks = 0;
    this.rejectPendingWaiters(new Error('连接已关闭'));
    if (ws === undefined) {
      this.connected = false;
      return;
    }
    this.client = undefined;
    this.connected = false;
    try {
      await ws.close();
    } catch (_ignored) {
    }
  }

  private clearTimers(): void {
    if (this.heartbeatTimer !== -1) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = -1;
    }
    if (this.reconnectTimer !== -1) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
    this.clearKeepAliveRetryTimer();
    this.keepAliveRetryAttempt = 0;
  }

  private recordTraffic(bytes: number): void {
    if (this.bgTask !== undefined) {
      this.bgTask.reportBytes(bytes);
    }
  }

  private nextSeq(): number {
    this.seq += 1;
    return this.seq;
  }

  private cloneRoutes(list: RouteRuleInput[]): RouteRuleInput[] {
    const out: RouteRuleInput[] = [];
    for (let i: number = 0; i < list.length; i++) {
      out.push({ cidr: list[i].cidr, action: list[i].action, comment: list[i].comment });
    }
    return out;
  }

  private cloneDnsRules(list: DnsRuleInput[]): DnsRuleInput[] {
    const out: DnsRuleInput[] = [];
    for (let i: number = 0; i < list.length; i++) {
      out.push(this.cloneDnsRule(list[i]));
    }
    return out;
  }

  private cloneDnsRule(r: DnsRuleInput): DnsRuleInput {
    return {
      id: r.id,
      match: r.match,
      pattern: r.pattern,
      action: r.action,
      answerIp: r.answerIp,
      dnsServer: r.dnsServer,
      comment: r.comment
    };
  }

  private serializeRoutes(list: RouteRuleInput[]): Record<string, Object>[] {
    const out: Record<string, Object>[] = [];
    for (let i: number = 0; i < list.length; i++) {
      const obj: Record<string, Object> = {
        'cidr': list[i].cidr,
        'action': list[i].action
      };
      if (list[i].comment !== undefined) {
        obj['comment'] = list[i].comment as string;
      }
      out.push(obj);
    }
    return out;
  }

  private serializeDnsRules(list: DnsRuleInput[]): Record<string, Object>[] {
    const out: Record<string, Object>[] = [];
    for (let i: number = 0; i < list.length; i++) {
      const d: DnsRuleInput = list[i];
      const obj: Record<string, Object> = {
        'id': d.id,
        'match': d.match,
        'pattern': d.pattern,
        'action': d.action
      };
      if (d.answerIp !== undefined) {
        obj['answerIp'] = d.answerIp;
      }
      if (d.dnsServer !== undefined) {
        obj['dnsServer'] = d.dnsServer;
      }
      if (d.comment !== undefined) {
        obj['comment'] = d.comment;
      }
      out.push(obj);
    }
    return out;
  }

  private emit(type: string, message: string, code?: number): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '[%{public}s] %{public}s', type, message);
    if (this.config.onEvent !== undefined) {
      try {
        this.config.onEvent({
          type: type,
          ts: Date.now(),
          message: message,
          code: code
        });
      } catch (_ignored) {
      }
    }
    this.notifyState();
  }

  private notifyState(): void {
    if (this.config.onStateChange !== undefined) {
      try {
        this.config.onStateChange(this.getSnapshot());
      } catch (_ignored) {
      }
    }
  }

  private enqueue<T>(action: () => Promise<T>): Promise<T> {
    const op: Promise<T> = this.opTail.then(action);
    this.opTail = op.then((): void => {}, (): void => {});
    return op;
  }
}
