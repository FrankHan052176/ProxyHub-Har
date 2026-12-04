import common from '@ohos.app.ability.common';
import OpenLinkOptions from '@ohos.app.ability.OpenLinkOptions';
import { BusinessError } from '@ohos.base';
import dataShare from '@ohos.data.dataShare';
import hilog from '@ohos.hilog';
import socket from '@ohos.net.socket';

const LOG_DOMAIN: number = 0x1235;
const LOG_TAG: string = 'ProxyHubDiscovery';

export const DEFAULT_HUB_BUNDLE_NAME: string = 'top.frankhan.proxyhub';
export const DEFAULT_HUB_LAUNCH_URI: string = 'proxyhub://open';
export const META_PATH: string = 'proxyhub/meta';
export const ENDPOINT_PATH: string = 'proxyhub/endpoint';

export type DiscoveryMethod = 'datashare_direct';

export interface DiscoveryOptions {
  /** Target ProxyHub bundleName. Default: 'top.frankhan.proxyhub'. */
  hubBundleName?: string;
}

export interface DiscoveredHubEndpoint {
  host: string;
  port: number;
  wsUrl: string;
  protocol: string;
  hubBundle: string;
  updatedAt: number;
  via: DiscoveryMethod;
  endpointUri: string;
}

export interface ProxyHubStatus {
  /** Whether ProxyHub is installed on the device (via static crossAppSharedConfig or live endpoint). */
  installed: boolean;
  /** Whether ProxyHub has published a live control endpoint. */
  running: boolean;
  /** Target ProxyHub bundleName that was queried. */
  hubBundleName: string;
  /** Deep Link URI used to launch ProxyHub. */
  launchUri: string;
  /** Live WebSocket endpoint if ProxyHub is running. */
  endpoint?: DiscoveredHubEndpoint;
}

export interface OpenProxyHubOptions {
  /** Target ProxyHub bundleName. Default: 'top.frankhan.proxyhub'. */
  hubBundleName?: string;
  /** Request ProxyHub to start the VPN tunnel immediately after opening. Default: false. */
  autoStartVpn?: boolean;
  /** Suppress the system "no app available" dialog if ProxyHub is not installed. Default: false. */
  hideFailureTipDialog?: boolean;
  /**
   * Optional timeout in ms to wait for ProxyHub's control endpoint to become ready after launching.
   * Default: 0 (return immediately after triggering openLink).
   */
  waitReadyTimeoutMs?: number;
}

export function buildMetaUri(hubBundleName: string): string {
  return `datashareproxy://${hubBundleName}/${META_PATH}`;
}

export function buildEndpointUri(hubBundleName: string): string {
  return `datashareproxy://${hubBundleName}/${ENDPOINT_PATH}`;
}

function normalizeHubBundle(options?: DiscoveryOptions): string {
  return options?.hubBundleName !== undefined && options.hubBundleName.trim().length > 0
    ? options.hubBundleName.trim() : DEFAULT_HUB_BUNDLE_NAME;
}

function parseMetaLaunchUri(raw: string | number | boolean | undefined): string {
  if (typeof raw !== 'string' || raw.length === 0) {
    return DEFAULT_HUB_LAUNCH_URI;
  }
  try {
    const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
    const scheme: Object | undefined = obj['scheme'];
    if (typeof scheme === 'string' && scheme.trim().length > 0) {
      return scheme.trim();
    }
  } catch (_ignored) {
  }
  return DEFAULT_HUB_LAUNCH_URI;
}

function parseEndpointValue(
  raw: string | number | boolean | undefined,
  hubBundleName: string,
  endpointUri: string
): DiscoveredHubEndpoint | undefined {
  if (typeof raw !== 'string' || raw.length === 0) {
    return undefined;
  }
  try {
    const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
    const host: string = typeof obj['host'] === 'string' && (obj['host'] as string).length > 0
      ? (obj['host'] as string) : '127.0.0.1';
    const portVal: number = typeof obj['port'] === 'number' ? Math.floor(obj['port'] as number) : 0;
    if (portVal <= 0 || portVal > 65535) {
      return undefined;
    }
    const protocol: string = typeof obj['protocol'] === 'string' ? (obj['protocol'] as string) : 'proxyhub/v1';
    const hubBundle: string = typeof obj['hubBundle'] === 'string' ? (obj['hubBundle'] as string) : hubBundleName;
    const updatedAt: number = typeof obj['updatedAt'] === 'number' ? (obj['updatedAt'] as number) : 0;
    return {
      host: host,
      port: portVal,
      wsUrl: `ws://${host}:${portVal}`,
      protocol: protocol,
      hubBundle: hubBundle,
      updatedAt: updatedAt,
      via: 'datashare_direct',
      endpointUri: endpointUri
    };
  } catch (_ignored) {
    return undefined;
  }
}

async function probeEndpointAlive(host: string, port: number, timeoutMs: number): Promise<boolean> {
  if (port <= 0 || port > 65535) {
    return false;
  }
  const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
  try {
    await tcp.connect({
      address: {
        address: host,
        port: port,
        family: 1
      },
      timeout: timeoutMs
    });
    return true;
  } catch (_ignored) {
    return false;
  } finally {
    try {
      await tcp.close();
    } catch (_closeErr) {
    }
  }
}

/**
 * Checks whether ProxyHub is installed and whether its control gateway is currently running.
 * Never throws on "not installed" or "not running"; requires zero extra permissions or querySchemes.
 * Verifies loopback TCP reachability on the published endpoint so stale ports from killed processes
 * are accurately reported as `running: false`.
 */
export async function checkProxyHub(options?: DiscoveryOptions): Promise<ProxyHubStatus> {
  const hubBundle: string = normalizeHubBundle(options);
  const metaUri: string = buildMetaUri(hubBundle);
  const endpointUri: string = buildEndpointUri(hubBundle);
  const config: dataShare.DataProxyConfig = {
    type: dataShare.DataProxyType.SHARED_CONFIG
  };

  let installed: boolean = false;
  let launchUri: string = DEFAULT_HUB_LAUNCH_URI;
  let endpoint: DiscoveredHubEndpoint | undefined = undefined;

  try {
    const handle: dataShare.DataProxyHandle = await dataShare.createDataProxyHandle();
    const results: dataShare.DataProxyGetResult[] = await handle.get([metaUri, endpointUri], config);
    for (let i: number = 0; i < results.length; i++) {
      const item: dataShare.DataProxyGetResult = results[i];
      if (item.uri === metaUri && item.result === dataShare.DataProxyErrorCode.SUCCESS) {
        installed = true;
        launchUri = parseMetaLaunchUri(item.value);
      } else if (item.uri === endpointUri && item.result === dataShare.DataProxyErrorCode.SUCCESS) {
        const parsed: DiscoveredHubEndpoint | undefined = parseEndpointValue(item.value, hubBundle, endpointUri);
        if (parsed !== undefined) {
          endpoint = parsed;
          installed = true;
        }
      }
    }
  } catch (error) {
    const err: BusinessError = error as BusinessError;
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'checkProxyHub warn %{public}d %{public}s',
      typeof err.code === 'number' ? err.code : -1, err.message || String(error));
  }

  let liveEndpoint: DiscoveredHubEndpoint | undefined = undefined;
  if (endpoint !== undefined) {
    const alive: boolean = await probeEndpointAlive(endpoint.host, endpoint.port, 300);
    if (alive) {
      liveEndpoint = endpoint;
    }
  }

  return {
    installed: installed,
    running: liveEndpoint !== undefined,
    hubBundleName: hubBundle,
    launchUri: launchUri,
    endpoint: liveEndpoint
  };
}

/**
 * Launches ProxyHub via its Deep Link (`proxyhub://open`), optionally requesting VPN startup
 * and waiting until its DataShare control endpoint becomes ready.
 */
export async function openProxyHub(
  context: common.UIAbilityContext,
  options?: OpenProxyHubOptions
): Promise<ProxyHubStatus> {
  const hubBundle: string = normalizeHubBundle({ hubBundleName: options?.hubBundleName });
  const initialStatus: ProxyHubStatus = await checkProxyHub({ hubBundleName: hubBundle });
  const baseUri: string = initialStatus.launchUri.length > 0 ? initialStatus.launchUri : DEFAULT_HUB_LAUNCH_URI;
  const link: string = options?.autoStartVpn === true
    ? `${baseUri}${baseUri.indexOf('?') >= 0 ? '&' : '?'}action=startVpn`
    : baseUri;

  const linkOptions: OpenLinkOptions = {
    appLinkingOnly: false,
    hideFailureTipDialog: options?.hideFailureTipDialog === true
  };
  if (options?.autoStartVpn === true) {
    linkOptions.parameters = { 'action': 'startVpn' };
  }

  await context.openLink(link, linkOptions);

  const waitMs: number = options?.waitReadyTimeoutMs !== undefined && options.waitReadyTimeoutMs > 0
    ? Math.floor(options.waitReadyTimeoutMs) : 0;
  if (waitMs <= 0) {
    return await checkProxyHub({ hubBundleName: hubBundle });
  }

  const deadline: number = Date.now() + waitMs;
  while (Date.now() < deadline) {
    const latest: ProxyHubStatus = await checkProxyHub({ hubBundleName: hubBundle });
    if (latest.running) {
      return latest;
    }
    const remaining: number = deadline - Date.now();
    if (remaining <= 0) {
      break;
    }
    const sleepMs: number = Math.min(250, remaining);
    await new Promise<void>((resolve): void => {
      setTimeout((): void => resolve(), sleepMs);
    });
  }
  return await checkProxyHub({ hubBundleName: hubBundle });
}

/**
 * Discovers ProxyHub's live loopback WebSocket port via HarmonyOS 26+ DataShare (SHARED_CONFIG, allowList=['all']).
 * Requires zero extra permissions and zero hardcoded port numbers in third-party apps.
 */
export async function discoverProxyHubEndpoint(options?: DiscoveryOptions): Promise<DiscoveredHubEndpoint> {
  const hubBundle: string = normalizeHubBundle(options);
  const endpointUri: string = buildEndpointUri(hubBundle);
  const config: dataShare.DataProxyConfig = {
    type: dataShare.DataProxyType.SHARED_CONFIG
  };

  let handle: dataShare.DataProxyHandle;
  try {
    handle = await dataShare.createDataProxyHandle();
  } catch (error) {
    const err: BusinessError = error as BusinessError;
    throw new Error(`创建 DataShare 句柄失败 (${err.code}: ${err.message})`);
  }

  let results: dataShare.DataProxyGetResult[];
  try {
    results = await handle.get([endpointUri], config);
  } catch (error) {
    const err: BusinessError = error as BusinessError;
    throw new Error(`读取 ProxyHub DataShare 失败 (${err.code}: ${err.message})`);
  }

  if (results.length === 0) {
    throw new Error(`未返回 ProxyHub 共享配置 (${endpointUri})`);
  }
  const first: dataShare.DataProxyGetResult = results[0];
  if (first.result === dataShare.DataProxyErrorCode.SUCCESS) {
    const parsed: DiscoveredHubEndpoint | undefined = parseEndpointValue(first.value, hubBundle, endpointUri);
    if (parsed !== undefined) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'Discovered %{public}s directly via DataShare', parsed.wsUrl);
      return parsed;
    }
    throw new Error(`ProxyHub 共享配置内容格式无效 (${endpointUri})`);
  }
  if (first.result === dataShare.DataProxyErrorCode.URI_NOT_EXIST) {
    throw new Error(`未发现 ProxyHub 共享配置 (${endpointUri})，请确认 ProxyHub 已启动`);
  }
  if (first.result === dataShare.DataProxyErrorCode.NO_PERMISSION) {
    throw new Error(`无权读取 ProxyHub 共享配置 (${endpointUri})，请确认系统为 HarmonyOS API 26+ 且 ProxyHub 已以 allowList=['all'] 发布`);
  }
  throw new Error(`读取 ProxyHub 共享配置失败 result=${first.result}`);
}

/**
 * Subscribes to ProxyHub endpoint updates via DataShare so a third-party app is notified
 * immediately if ProxyHub restarts or switches its listening port. Returns an unsubscribe function.
 */
export async function watchProxyHubEndpoint(
  onUpdate: (endpoint: DiscoveredHubEndpoint) => void,
  options?: DiscoveryOptions
): Promise<() => void> {
  const hubBundle: string = normalizeHubBundle(options);
  const endpointUri: string = buildEndpointUri(hubBundle);
  const config: dataShare.DataProxyConfig = {
    type: dataShare.DataProxyType.SHARED_CONFIG
  };
  const handle: dataShare.DataProxyHandle = await dataShare.createDataProxyHandle();
  const listener = (err: BusinessError, changes: dataShare.DataProxyChangeInfo[]): void => {
    if (err) {
      return;
    }
    for (let i: number = 0; i < changes.length; i++) {
      const parsed: DiscoveredHubEndpoint | undefined = parseEndpointValue(
        changes[i].value, hubBundle, endpointUri
      );
      if (parsed !== undefined) {
        onUpdate(parsed);
      }
    }
  };
  handle.on('dataChange', [endpointUri], config, listener);
  return (): void => {
    try {
      handle.off('dataChange', [endpointUri], config, listener);
    } catch (_ignored) {
    }
  };
}
