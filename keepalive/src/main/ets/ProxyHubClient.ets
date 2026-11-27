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
import { ProxyKeepAliveEvent, ProxyKeepAliveSnapshot } from './KeepAliveTypes';
import { ProxyKeepAliveManager } from './ProxyKeepAliveManager';
import {
  DnsPolicyInput,
  DnsRuleInput,
  L3TunSessionInfo,
  LoopBypassMode,
  ProxyHubClientConfig,
  ProxyHubClientEvent,
  ProxyHubClientSnapshot,
  RouteRuleInput,
  UpstreamEndpoint,
  VirtualTunBridgeStats
} from './ProxyHubClientTypes';

interface TrafficRecord {
  ts: number;
  bytes: number;
}

const LOG_DOMAIN: number = 0x1235;
const LOG_TAG: string = 'ProxyHubClient';
const DEFAULT_HEARTBEAT_INTERVAL_MS: number = 20000;
const DEFAULT_HEARTBEAT_TIMEOUT_MS: number = 75000;
const DEFAULT_WINDOW_MS: number = 30000;
const DEFAULT_MIN_WINDOW_BYTES: number = 18432;
const DEFAULT_CHUNK_BYTES: number = 10240;
const RECONNECT_BACKOFF_MS: number[] = [1000, 2000, 5000, 10000];
const MAX_ICON_BYTES: number = 65536;

export class ProxyHubClient {
  private readonly context: common.UIAbilityContext;
  private readonly config: ProxyHubClientConfig;
  private readonly clientId: string;
  private readonly displayName: string;
  private readonly iconBase64: string;
  private readonly manualEndpoint: string;
  private readonly hubBundleName: string;
  private readonly discoveryTimeoutMs: number;
  private readonly heartbeatIntervalMs: number;
  private readonly heartbeatTimeoutMs: number;
  private readonly autoReconnect: boolean;
  private readonly keepAliveEnabled: boolean;
  private readonly floorEnabled: boolean;
  private readonly floorWindowMs: number;
  private readonly floorMinBytes: number;
  private readonly floorChunkBytes: number;
  private readonly keepAlive: ProxyKeepAliveManager;
  private readonly padPool: string;

  private activeEndpoint: string = '';
  private discoveredVia: 'none' | 'manual' | 'datashare_direct' | 'datashare_handshake' = 'none';
  private priority: number;
  private bypassMode: LoopBypassMode;
  private upstream: UpstreamEndpoint;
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
  private heartbeatSentCount: number = 0;
  private heartbeatAckCount: number = 0;
  private lastAckMessage: string = '';
  private lastError: string = '';
  private samples: TrafficRecord[] = [];
  private opTail: Promise<void> = Promise.resolve();

  private l3TunFd: number = -1;
  private l3TunInfo: L3TunSessionInfo | undefined = undefined;
  private lastVtunTotalBytes: number = 0;

  constructor(context: common.UIAbilityContext, config: ProxyHubClientConfig) {
    this.context = context;
    this.config = config;
    this.clientId = config.clientId !== undefined && config.clientId.length > 0
      ? config.clientId : context.abilityInfo.bundleName;
    this.displayName = config.displayName.length > 0 ? config.displayName : this.clientId;
    this.iconBase64 = this.encodeIcon(config.iconBytes, config.iconBase64);
    this.priority = Math.floor(config.priority);
    this.bypassMode = config.bypassMode === 'self_protect' ? 'self_protect' : 'blocked_app';
    this.manualEndpoint = config.endpoint !== undefined ? config.endpoint.trim() : '';
    this.hubBundleName = config.hubBundleName !== undefined && config.hubBundleName.trim().length > 0
      ? config.hubBundleName.trim() : DEFAULT_HUB_BUNDLE_NAME;
    this.discoveryTimeoutMs = config.discoveryTimeoutMs !== undefined
      ? Math.max(1000, Math.floor(config.discoveryTimeoutMs)) : 5000;
    this.activeEndpoint = this.manualEndpoint;
    this.discoveredVia = this.manualEndpoint.length > 0 ? 'manual' : 'none';
    this.heartbeatIntervalMs = config.heartbeatIntervalMs !== undefined
      ? Math.max(3000, Math.floor(config.heartbeatIntervalMs)) : DEFAULT_HEARTBEAT_INTERVAL_MS;
    this.heartbeatTimeoutMs = config.heartbeatTimeoutMs !== undefined
      ? Math.max(10000, Math.floor(config.heartbeatTimeoutMs)) : DEFAULT_HEARTBEAT_TIMEOUT_MS;
    this.autoReconnect = config.autoReconnect !== false;
    this.keepAliveEnabled = config.keepAliveEnabled !== false;
    this.floorEnabled = config.trafficFloor?.enabled !== false;
    this.floorWindowMs = config.trafficFloor?.windowMs !== undefined
      ? Math.max(10000, Math.floor(config.trafficFloor.windowMs)) : DEFAULT_WINDOW_MS;
    this.floorMinBytes = config.trafficFloor?.minBytesPerWindow !== undefined
      ? Math.max(0, Math.floor(config.trafficFloor.minBytesPerWindow)) : DEFAULT_MIN_WINDOW_BYTES;
    this.floorChunkBytes = config.trafficFloor?.chunkBytes !== undefined
      ? Math.min(65536, Math.max(256, Math.floor(config.trafficFloor.chunkBytes))) : DEFAULT_CHUNK_BYTES;
    this.padPool = 'P'.repeat(this.floorChunkBytes);

    this.upstream = config.upstream !== undefined
      ? this.cloneUpstream(config.upstream)
      : { type: 'direct', host: '127.0.0.1', port: 0 };
    this.routes = config.routes !== undefined ? this.cloneRoutes(config.routes) : [];
    this.dnsServers = config.dns !== undefined ? config.dns.servers.slice() : [];
    this.dnsRules = config.dns !== undefined ? this.cloneDnsRules(config.dns.rules) : [];

    this.keepAlive = new ProxyKeepAliveManager(context, {
      endpoint: '',
      notification: config.notification,
      trafficFloor: { enabled: false },
      observeSuspend: config.observeSuspend === true,
      onEvent: (ev: ProxyKeepAliveEvent): void => {
        this.emit(`keepalive_${ev.type}`, ev.message, ev.code);
      },
      onStateChange: (_snap: ProxyKeepAliveSnapshot): void => {
        this.notifyState();
      }
    });
  }

  getSnapshot(): ProxyHubClientSnapshot {
    const ka: ProxyKeepAliveSnapshot = this.keepAlive.getSnapshot();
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
      clientId: this.clientId,
      displayName: this.displayName,
      priority: this.priority,
      bypassMode: this.bypassMode,
      endpoint: this.activeEndpoint,
      discoveredVia: this.discoveredVia,
      taskState: ka.taskState,
      notificationPublishCount: ka.notificationPublishCount,
      notificationFailCount: ka.notificationFailCount,
      heartbeatSentCount: this.heartbeatSentCount,
      heartbeatAckCount: this.heartbeatAckCount,
      routeCount: this.routes.length,
      dnsServerCount: this.dnsServers.length,
      dnsRuleCount: this.dnsRules.length,
      l3TunUdpPort: activePort,
      l3TunFd: this.l3TunFd,
      l3SessionToken: activeToken,
      lastAckMessage: this.lastAckMessage,
      lastError: this.lastError
    };
  }

  /**
   * Open the native VirtualTunBridge and return a standard POSIX L3 TUN file descriptor (`int tunFd`)
   * bridged over 127.0.0.1 UDP to ProxyHub's TunEngine.
   */
  openVirtualTun(mtu?: number): number {
    const existing: VirtualTunBridgeStats = this.getVirtualTunStats();
    if (existing.active && existing.tunFd >= 0) {
      this.l3TunFd = existing.tunFd;
      return this.l3TunFd;
    }
    const targetMtu: number = mtu !== undefined && mtu >= 576
      ? Math.floor(mtu)
      : (this.upstream.mtu !== undefined && this.upstream.mtu >= 576
        ? Math.floor(this.upstream.mtu)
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

  /** Report host app real business bytes so heartbeats skip padding when real traffic is active. */
  reportBusinessBytes(bytes: number): void {
    if (!Number.isFinite(bytes) || bytes <= 0) {
      return;
    }
    const whole: number = Math.floor(bytes);
    this.recordTraffic(whole);
  }

  start(): Promise<ProxyHubClientSnapshot> {
    return this.enqueue(async (): Promise<ProxyHubClientSnapshot> => {
      if (this.running) {
        return this.getSnapshot();
      }
      this.running = true;
      this.lastError = '';
      this.samples = [];
      try {
        await this.connectAndRegister();
        this.startHeartbeatLoop();
        if (this.keepAliveEnabled) {
          try {
            await this.keepAlive.start();
            this.keepAlive.setExternalConnected(true);
          } catch (kaErr) {
            const e: BusinessError = kaErr as BusinessError;
            const code: number = typeof e.code === 'number' ? e.code : -1;
            this.emit('keepalive_deferred', `DATA_TRANSFER 暂未拉起 (${code}: ${e.message || String(kaErr)})，将在前台调用 onAppForeground() 时自动补申`, code);
          }
        }
        this.emit('started', `已连接 ProxyHub (${this.activeEndpoint}, via=${this.discoveredVia}) 并注册策略`, 0);
        return this.getSnapshot();
      } catch (error) {
        const err: BusinessError = error as BusinessError;
        this.lastError = `${typeof err.code === 'number' ? err.code : -1}: ${err.message || String(error)}`;
        this.emit('start_failed', this.lastError, typeof err.code === 'number' ? err.code : -1);
        await this.cleanup(false);
        throw error as Error;
      }
    });
  }

  /** Call from host UIAbility.onBackground() to suppress routine background UI snapshot notifications. */
  onAppBackground(): void {
    this.appForeground = false;
    this.keepAlive.setBackgroundMode(true);
  }

  /** Call from host UIAbility.onForeground() to re-acquire DATA_TRANSFER if it was deferred or cancelled. */
  onAppForeground(): void {
    this.appForeground = true;
    this.keepAlive.setBackgroundMode(false);
    if (this.running && this.keepAliveEnabled && this.keepAlive.getSnapshot().taskState !== 'active') {
      this.keepAlive.ensureContinuousTask().then((): void => {
        this.keepAlive.setExternalConnected(this.connected);
      }).catch((): void => {});
    }
    this.notifyState();
  }

  updatePolicy(
    routes: RouteRuleInput[],
    dns: DnsPolicyInput,
    priority?: number,
    upstream?: UpstreamEndpoint
  ): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      this.routes = this.cloneRoutes(routes);
      this.dnsServers = dns.servers.slice();
      this.dnsRules = this.cloneDnsRules(dns.rules);
      if (priority !== undefined) {
        this.priority = Math.floor(priority);
      }
      if (upstream !== undefined) {
        this.upstream = this.cloneUpstream(upstream);
      }
      this.notifyState();
      if (this.connected) {
        await this.sendPolicyFrame('update_policy');
      }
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

  stop(): Promise<ProxyHubClientSnapshot> {
    return this.enqueue(async (): Promise<ProxyHubClientSnapshot> => {
      await this.cleanup(true);
      this.emit('stopped', '已主动断开 ProxyHub 并撤回策略', 0);
      return this.getSnapshot();
    });
  }

  private async cleanup(sendUnregister: boolean): Promise<void> {
    this.running = false;
    this.clearTimers();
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
    this.closeVirtualTun(false);
    this.l3TunInfo = undefined;
    this.registered = false;
    this.keepAlive.setExternalConnected(false);
    if (this.keepAliveEnabled) {
      await this.keepAlive.stop();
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
    this.emit('endpoint_discovered', `通过 DataShare(${found.via}) 发现端口 ${found.port} (${found.wsUrl})`, 0);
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
        this.keepAlive.setExternalConnected(true);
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
        this.keepAlive.setExternalConnected(false);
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

    await this.sendPolicyFrame('register');
  }

  private handleServerMessage(raw: string): void {
    if (raw.startsWith('{"type":"heartbeat_ack"')) {
      this.heartbeatAckCount += 1;
      this.lastAckMessage = 'ok';
      if (this.appForeground) {
        this.notifyState();
      }
      return;
    }
    try {
      const msg: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const type: string = typeof msg['type'] === 'string' ? msg['type'] as string : '';
      const message: string = typeof msg['message'] === 'string' ? msg['message'] as string : type;
      if (type === 'register_ack' || type === 'policy_ack' || type === 'update_policy_ack') {
        const rawBypass: string = typeof msg['bypassMode'] === 'string' ? (msg['bypassMode'] as string) : '';
        if (rawBypass === 'self_protect') {
          this.bypassMode = 'self_protect';
        } else if (rawBypass === 'blocked_app') {
          this.bypassMode = 'blocked_app';
        }
        this.registered = true;
        this.lastAckMessage = message;
        this.emit(type, message, 0);
        const l3Info: L3TunSessionInfo | undefined = this.parseL3TunInfo(msg['l3Tun']);
        if (l3Info !== undefined) {
          this.applyL3TunInfo(l3Info);
        }
      } else if (type === 'l3_tun_ready') {
        const l3Info: L3TunSessionInfo | undefined = this.parseL3TunInfo(msg['l3Tun']);
        if (l3Info !== undefined) {
          this.applyL3TunInfo(l3Info);
        }
      } else if (type === 'heartbeat_ack') {
        this.heartbeatAckCount += 1;
        this.lastAckMessage = message;
        if (this.appForeground) {
          this.notifyState();
        }
      } else if (type === 'error') {
        this.lastError = message;
        this.emit('hub_error', message, -1);
      }
    } catch (_ignored) {
    }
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

  private startHeartbeatLoop(): void {
    if (this.heartbeatTimer !== -1) {
      clearInterval(this.heartbeatTimer);
    }
    this.heartbeatTimer = setInterval((): void => {
      this.sendHeartbeatTick().catch((err: BusinessError): void => {
        this.lastError = `${typeof err.code === 'number' ? err.code : -1}: ${err.message || String(err)}`;
        this.emit('heartbeat_failed', this.lastError, typeof err.code === 'number' ? err.code : -1);
      });
    }, this.heartbeatIntervalMs);
  }

  private async sendHeartbeatTick(): Promise<void> {
    if (!this.running || !this.connected || this.client === undefined) {
      return;
    }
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

    let pad: string = '';
    if (this.floorEnabled) {
      const recent: number = this.getRecentWindowBytes();
      if (recent < this.floorMinBytes) {
        const deficit: number = this.floorMinBytes - recent;
        const need: number = Math.min(this.floorChunkBytes, Math.max(1024, Math.ceil(deficit / 2)));
        pad = need === this.floorChunkBytes ? this.padPool : this.padPool.substring(0, need);
      }
    }
    const payload: Record<string, Object> = {
      'type': 'heartbeat',
      'seq': this.nextSeq(),
      'clientId': this.clientId,
      'ts': Date.now()
    };
    if (pad.length > 0) {
      payload['pad'] = pad;
    }
    await this.sendJson(payload);
    this.heartbeatSentCount += 1;
  }

  private async sendPolicyFrame(frameType: string): Promise<void> {
    const upstreamObj: Record<string, Object> = {
      'type': this.upstream.type
    };
    if (this.upstream.host !== undefined) {
      upstreamObj['host'] = this.upstream.host;
    } else if (this.upstream.type !== 'l3_tun') {
      upstreamObj['host'] = '127.0.0.1';
    }
    if (this.upstream.port !== undefined) {
      upstreamObj['port'] = this.upstream.port;
    } else if (this.upstream.type !== 'l3_tun') {
      upstreamObj['port'] = 0;
    }
    if (this.upstream.tunIp !== undefined && this.upstream.tunIp.length > 0) {
      upstreamObj['tunIp'] = this.upstream.tunIp;
    }
    if (this.upstream.mtu !== undefined && this.upstream.mtu > 0) {
      upstreamObj['mtu'] = Math.floor(this.upstream.mtu);
    }
    if (this.upstream.respondIcmp !== undefined) {
      upstreamObj['respondIcmp'] = this.upstream.respondIcmp;
    }
    if (this.upstream.inboundLocalProxy !== undefined) {
      upstreamObj['inboundLocalProxy'] = this.upstream.inboundLocalProxy;
    }

    const dnsObj: Record<string, Object> = {
      'servers': this.dnsServers.slice(),
      'rules': this.serializeDnsRules(this.dnsRules)
    };
    await this.sendJson({
      'type': frameType,
      'seq': this.nextSeq(),
      'clientId': this.clientId,
      'displayName': this.displayName,
      'iconBase64': this.iconBase64,
      'priority': this.priority,
      'bypassMode': this.bypassMode,
      'heartbeatTimeoutMs': this.heartbeatTimeoutMs,
      'upstream': upstreamObj,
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

  private async closeSocket(): Promise<void> {
    const ws: webSocket.WebSocket | undefined = this.client;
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
  }

  private recordTraffic(bytes: number): void {
    const now: number = Date.now();
    const len: number = this.samples.length;
    if (len > 0 && now - this.samples[len - 1].ts < 1000) {
      this.samples[len - 1].bytes += bytes;
    } else {
      this.samples.push({ ts: now, bytes: bytes });
    }
    this.pruneSamples(now);
    this.keepAlive.reportBusinessBytes(bytes);
  }

  private getRecentWindowBytes(): number {
    const now: number = Date.now();
    this.pruneSamples(now);
    let total: number = 0;
    for (let i: number = 0; i < this.samples.length; i++) {
      total += this.samples[i].bytes;
    }
    return total;
  }

  private pruneSamples(now: number): void {
    const cutoff: number = now - this.floorWindowMs;
    while (this.samples.length > 0 && this.samples[0].ts < cutoff) {
      this.samples.shift();
    }
  }

  private nextSeq(): number {
    this.seq += 1;
    return this.seq;
  }

  private cloneUpstream(u: UpstreamEndpoint): UpstreamEndpoint {
    return {
      type: u.type,
      host: u.host,
      port: u.port,
      tunIp: u.tunIp,
      mtu: u.mtu,
      respondIcmp: u.respondIcmp,
      inboundLocalProxy: u.inboundLocalProxy
    };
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
      out.push({
        'cidr': list[i].cidr,
        'action': list[i].action,
        'comment': list[i].comment === undefined ? '' : list[i].comment!
      });
    }
    return out;
  }

  private serializeDnsRules(list: DnsRuleInput[]): Record<string, Object>[] {
    const out: Record<string, Object>[] = [];
    for (let i: number = 0; i < list.length; i++) {
      out.push({
        'id': list[i].id,
        'match': list[i].match,
        'pattern': list[i].pattern,
        'action': list[i].action,
        'answerIp': list[i].answerIp === undefined ? '' : list[i].answerIp!,
        'dnsServer': list[i].dnsServer === undefined ? '' : list[i].dnsServer!,
        'comment': list[i].comment === undefined ? '' : list[i].comment!
      });
    }
    return out;
  }

  private emit(type: string, message: string, code?: number): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s %{public}s', type, message);
    if (this.config.onEvent !== undefined) {
      try {
        this.config.onEvent({ type: type, ts: Date.now(), message: message, code: code });
      } catch (_ignored) {
      }
    }
    if (!this.appForeground && type === 'keepalive_liveview_refreshed') {
      return;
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
