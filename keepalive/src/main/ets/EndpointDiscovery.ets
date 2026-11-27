import { BusinessError } from '@ohos.base';
import dataShare from '@ohos.data.dataShare';
import hilog from '@ohos.hilog';

const LOG_DOMAIN: number = 0x1235;
const LOG_TAG: string = 'ProxyHubDiscovery';

export const DEFAULT_HUB_BUNDLE_NAME: string = 'top.frankhan.proxyhub';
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

export function buildEndpointUri(hubBundleName: string): string {
  return `datashareproxy://${hubBundleName}/${ENDPOINT_PATH}`;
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

/**
 * Discovers ProxyHub's live loopback WebSocket port via HarmonyOS 26+ DataShare (SHARED_CONFIG, allowList=['all']).
 * Requires zero extra permissions and zero hardcoded port numbers in third-party apps.
 */
export async function discoverProxyHubEndpoint(options?: DiscoveryOptions): Promise<DiscoveredHubEndpoint> {
  const hubBundle: string = options?.hubBundleName !== undefined && options.hubBundleName.trim().length > 0
    ? options.hubBundleName.trim() : DEFAULT_HUB_BUNDLE_NAME;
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
  const hubBundle: string = options?.hubBundleName !== undefined && options.hubBundleName.trim().length > 0
    ? options.hubBundleName.trim() : DEFAULT_HUB_BUNDLE_NAME;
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
