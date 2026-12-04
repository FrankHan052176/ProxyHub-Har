import common from '@ohos.app.ability.common';
import vtun from 'libproxyhub_vtun.so';
import { formatProtectSocketResult, ProxyHubClient } from './ProxyHubClient';
import {
  DnsRuleInput,
  L3TunSessionInfo,
  PhysicalNetInfo,
  PolicyPatch,
  ProtectSocketResult,
  ProtectStats,
  ProxyHubClientSnapshot,
  RegisterL3TunOptions,
  ResolveHostFamily,
  ResolveHostResult,
  UnregisterOptions,
  VirtualTunBridgeStats
} from './ProxyHubClientTypes';

/**
 * High-level L3 TUN session handle returned by `registerProxyHubL3Tun()`.
 * Wraps `ProxyHubClient` with convenient incremental policy updates, authoritative socket protection,
 * and single-call teardown.
 */
export class ProxyHubSession {
  readonly client: ProxyHubClient;

  constructor(client: ProxyHubClient) {
    this.client = client;
  }

  /** Standard POSIX L3 TUN file descriptor (`-1` when closed). */
  get tunFd(): number {
    return this.client.getVirtualTunFd();
  }

  getSnapshot(): ProxyHubClientSnapshot {
    return this.client.getSnapshot();
  }

  getL3TunInfo(): L3TunSessionInfo | undefined {
    return this.client.getL3TunSessionInfo();
  }

  getVirtualTunStats(): VirtualTunBridgeStats {
    return this.client.getVirtualTunStats();
  }

  /** Returns the latest authoritative physical network pushed by ProxyHub. */
  getPhysicalNetwork(): PhysicalNetInfo | undefined {
    return this.client.getPhysicalNetwork();
  }

  /** Requests ProxyHub to immediately re-query the OS physical default network and return the latest info. */
  refreshPhysicalNetwork(timeoutMs?: number): Promise<PhysicalNetInfo> {
    return this.client.refreshPhysicalNetwork(timeoutMs);
  }

  /** Synchronously binds `socketFd` to ProxyHub's authoritative physical network (fail-closed when offline). */
  protectSocket(socketFd: number): ProtectSocketResult {
    return this.client.protectSocket(socketFd);
  }

  /** Protects `socketFd` and automatically refreshes the physical network from ProxyHub once on handover failure. */
  protectSocketWithRefresh(socketFd: number, timeoutMs?: number): Promise<ProtectSocketResult> {
    return this.client.protectSocketWithRefresh(socketFd, timeoutMs);
  }

  /** Returns native socket protection statistics. */
  getProtectStats(): ProtectStats {
    return this.client.getProtectStats();
  }

  /** Resolves a hostname via HarmonyOS native DNS cache on ProxyHub's authoritative physical network. */
  resolveHostOnPhysicalNet(host: string, family?: ResolveHostFamily): Promise<ResolveHostResult> {
    return this.client.resolveHostOnPhysicalNet(host, family);
  }

  /** Incrementally updates routes, DNS, priority, or L3 TUN attributes without resending unchanged fields. */
  updatePolicy(patch: PolicyPatch): Promise<void> {
    return this.client.patchPolicy(patch);
  }

  upsertDnsRules(rules: DnsRuleInput[]): Promise<void> {
    return this.client.upsertDnsRules(rules);
  }

  removeDnsRules(ruleIds: string[]): Promise<void> {
    return this.client.removeDnsRules(ruleIds);
  }

  onAppBackground(): void {
    this.client.onAppBackground();
  }

  onAppForeground(): void {
    this.client.onAppForeground();
  }

  reportBusinessBytes(bytes: number): void {
    this.client.reportBusinessBytes(bytes);
  }

  /** Unregisters from ProxyHub, revokes routes/DNS, stops bridge/background task, and optionally closes `tunFd`. */
  unregister(options?: UnregisterOptions): Promise<ProxyHubClientSnapshot> {
    return this.client.stop(options?.closeTunFd === true);
  }
}

/**
 * Process-wide convenience helper binding `socketFd` to the authoritative physical network synced by ProxyHub.
 * Fail-closed when no active physical network is known.
 */
export function protectProxyHubSocket(socketFd: number): ProtectSocketResult {
  const raw = vtun.protectSocket(Math.floor(socketFd));
  return formatProtectSocketResult(raw.ok, raw.netId, raw.errorCode);
}

/** Returns process-wide native socket protection statistics from `libproxyhub_vtun.so`. */
export function getProxyHubProtectStats(): ProtectStats {
  const raw = vtun.getProtectStats();
  return {
    physicalNetId: raw.physicalNetId,
    epoch: raw.epoch,
    okCount: raw.okCount,
    errCount: raw.errCount,
    lastErrorCode: raw.lastErrorCode
  };
}

/**
 * Registers this app with ProxyHub in L3 virtual TUN mode and returns a ready `ProxyHubSession`
 * containing a POSIX `tunFd` (`session.tunFd`). Automatically cleans up the opened `tunFd` if registration fails.
 */
export async function registerProxyHubL3Tun(
  context: common.UIAbilityContext,
  options?: RegisterL3TunOptions
): Promise<ProxyHubSession> {
  const opt: RegisterL3TunOptions = options !== undefined ? options : {};
  const mtu: number = opt.mtu !== undefined && opt.mtu >= 576 ? Math.floor(opt.mtu) : 1500;
  const client: ProxyHubClient = new ProxyHubClient(context, {
    clientId: opt.clientId,
    displayName: opt.displayName,
    iconBytes: opt.iconBytes,
    iconBase64: opt.iconBase64,
    priority: opt.priority,
    bypassMode: opt.bypassMode,
    endpoint: opt.endpoint,
    hubBundleName: opt.hubBundleName,
    heartbeatIntervalMs: opt.heartbeatIntervalMs,
    heartbeatTimeoutMs: opt.heartbeatTimeoutMs,
    autoReconnect: opt.autoReconnect,
    keepAlive: opt.keepAlive,
    tunIp: opt.tunIp,
    mtu: mtu,
    respondIcmp: opt.respondIcmp !== false,
    inboundLocalProxy: opt.inboundLocalProxy === true,
    routes: opt.routes,
    dns: opt.dns,
    onNetworkChange: opt.onNetworkChange,
    onStateChange: opt.onStateChange,
    onEvent: opt.onEvent
  });

  client.openVirtualTun(mtu);
  try {
    await client.start();
    return new ProxyHubSession(client);
  } catch (error) {
    client.closeVirtualTun(true);
    throw error as Error;
  }
}

/**
 * Unregisters a `ProxyHubSession` (or low-level `ProxyHubClient`) from ProxyHub and releases resources.
 */
export function unregisterProxyHub(
  target: ProxyHubSession | ProxyHubClient,
  options?: UnregisterOptions
): Promise<ProxyHubClientSnapshot> {
  if (target instanceof ProxyHubSession) {
    return target.unregister(options);
  }
  return target.stop(options?.closeTunFd === true);
}
