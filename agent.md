# @proxyhub/keepalive — LLM Agent Integration Reference (v2.0.0)

Target platform: HarmonyOS API 26+ (Stage model, `arm64-v8a`).
Transport: **L3 TUN only** (`l3_tun`). No SOCKS5 mode exists.

---

## 1. Package & Dependency Setup

```json5
// entry/oh-package.json5
{
  "dependencies": {
    "@proxyhub/keepalive": "file:./libs/keepalive.har"
  }
}
```

- Bundled native library: `libs/arm64-v8a/libproxyhub_vtun.so` (no CMake changes needed in host).
- Bundled permission: `ohos.permission.INTERNET` only.
- Default integration requires **zero** extra permissions or `backgroundModes` in host `module.json5`.
- Only if passing `keepAlive: true | { title, subtitle }`, host `module.json5` must declare:
  - `requestPermissions`: `[{ "name": "ohos.permission.KEEP_BACKGROUND_RUNNING" }]`
  - `abilities[].backgroundModes`: `["dataTransfer"]`

---

## 2. Exported ArkTS API (`@proxyhub/keepalive`)

### High-level API (preferred)

```ts
function checkProxyHub(options?: CheckProxyHubOptions): Promise<ProxyHubStatus>;
function openProxyHub(context: common.UIAbilityContext, options?: OpenProxyHubOptions): Promise<ProxyHubStatus>;
function registerProxyHubL3Tun(context: common.UIAbilityContext, options?: RegisterProxyHubL3Options): Promise<ProxyHubSession>;
function unregisterProxyHub(session: ProxyHubSession, options?: UnregisterProxyHubOptions): Promise<void>;
function protectProxyHubSocket(fd: number): SocketProtectResult;
function getProxyHubProtectStats(): SocketProtectStats;
```

### `ProxyHubStatus`
```ts
interface ProxyHubStatus {
  installed: boolean;        // Zero-permission DataShare check (datashareproxy://top.frankhan.proxyhub/proxyhub/meta)
  running: boolean;          // True when live control-plane port is published
  endpoint?: DiscoveredHubEndpoint;
  launchUri: string;         // Default: 'proxyhub://open'
}
```

### `RegisterProxyHubL3Options`
```ts
interface RegisterProxyHubL3Options {
  displayName?: string;
  iconBytes?: Uint8Array;
  priority?: number;                 // Higher wins; default 100
  bypassMode?: 'self_protect' | 'blocked_app'; // Default 'self_protect'
  tunIp?: string;                    // IPv4 string, e.g. '10.144.144.2'; omit if DHCP-assigned later
  mtu?: number;                      // Default 1500
  respondIcmp?: boolean;             // Default true
  inboundLocalProxy?: boolean;       // Default false; relays inbound TCP on tunIp -> 127.0.0.1:<dstPort>
  routes?: HubRouteRule[];           // { cidr: string; action: 'proxy' | 'direct' | 'block'; comment?: string }
  dns?: HubDnsConfig;                // { servers?: string[]; rules?: HubDnsRule[] }
  keepAlive?: boolean | { title?: string; subtitle?: string }; // Default false
  onNetworkChange?: (net: AuthoritativePhysicalNet, prev?: AuthoritativePhysicalNet) => void;
  onEvent?: (ev: ProxyHubClientEvent) => void;
  onStateChange?: (snap: ProxyHubClientSnapshot) => void;
}
```

### `ProxyHubSession` methods & properties
- `readonly tunFd: number` — Standard POSIX `int` fd (`AF_UNIX SOCK_DGRAM` socketpair) carrying raw IPv4 packets (`read`/`write`/`poll`/`epoll`). Automatically closed if `registerProxyHubL3Tun()` throws.
- `updatePolicy(patch: ProxyHubPolicyPatch): Promise<void>` — Hot-update `tunIp`, `routes`, `dns`, `priority`, `bypassMode`, `inboundLocalProxy`, `respondIcmp` with zero VPN restart.
- `upsertDnsRules(rules: HubDnsRule[]): Promise<void>`
- `removeDnsRules(ruleIds: string[]): Promise<void>`
- `protectSocket(fd: number): SocketProtectResult` — Synchronous binding of underlay socket to ProxyHub's authoritative physical net.
- `protectSocketWithRefresh(fd: number): Promise<SocketProtectResult>` — Refreshes physical net from ProxyHub on failure and retries.
- `refreshPhysicalNetwork(): Promise<AuthoritativePhysicalNet>`
- `resolveHostOnPhysicalNet(host: string, family?: 'ipv4' | 'ipv6' | 'all'): Promise<PhysicalDnsResult>`
- `onAppBackground(): void` / `onAppForeground(): void` — Call in `UIAbility.onBackground` / `onForeground` when `keepAlive` is enabled.
- `getSnapshot(): ProxyHubClientSnapshot`
- `close(options?: UnregisterProxyHubOptions): Promise<void>`

### Low-level API (only if `tunFd` must be opened before `start()`)
- `ProxyHubClient`: `openVirtualTun(mtu)`, `start()`, `stop()`, `closeVirtualTun(closeFd)`, `updatePolicy()`, `protectSocket(fd)`.
- `discoverProxyHubEndpoint()`, `watchProxyHubEndpoint(cb)`.

---

## 3. Native C ABI (`libproxyhub_vtun.so`)

Exported with `extern "C"` and `visibility("default")`. Call from C/C++/Rust/Go worker threads via `dlsym(RTLD_DEFAULT, ...)`:

```c
// Bind socket_fd to ProxyHub's authoritative physical network via OH_NetConn_BindSocket.
// Returns 0 on success.
// Fail-closed: returns -1001 if no valid physical network is available (prevents VPN TUN loop).
int32_t proxyhub_protect_socket(int32_t socket_fd);

// Read current authoritative physical netId (0 if unavailable) and monotonic epoch.
int32_t proxyhub_get_physical_net_id(void);
uint64_t proxyhub_get_physical_net_epoch(void);
```

- Host app does **not** need `ohos.permission.GET_NETWORK_INFO` or its own `NetConnection` watcher.
- ProxyHub pushes authoritative physical network updates (`netId`, `bearer`, `validated`, `dnsServers`, `epoch`) over the local control channel and atomically updates the native cache inside `libproxyhub_vtun.so`.

---

## 4. Routing, DNS & Lifecycle Invariants

1. **Zero-restart VPN**: ProxyHub holds a fixed `0.0.0.0/0` route (excluding `127.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/4`, `255.255.255.255/32`). With default `bypassMode: 'self_protect'`, client registration, policy updates, and disconnection never restart the system VPN.
2. **Route precedence**: `(priority DESC, prefixLength DESC)`. Unmatched traffic goes direct to the physical interface.
3. **DNS precedence**: `(priority DESC, matchRank DESC, patternLength DESC)` where `exact > suffix > keyword`. ProxyHub ships no built-in DNS rules.
   - `HubDnsRule`: `{ id: string; match: 'exact' | 'suffix' | 'keyword'; pattern: string; action: 'upstream' | 'static' | 'block' | 'direct'; dnsServer?: string; answerIp?: string; comment?: string }`.
   - `dnsServer` supports both local loopback authoritative resolvers (`127.0.0.1:<port>`) and servers reachable through `l3_tun` routes (e.g. `10.144.144.1:53`).
4. **Inbound TCP relay (`inboundLocalProxy: true`)**: Incoming TCP SYN packets to `tunIp:<dstPort>` are terminated by ProxyHub's lwIP stack and relayed to `127.0.0.1:<dstPort>`. Port `0`, ProxyHub's control port, and the L3 UDP port are hard-blocked.
5. **`tunFd` ownership on teardown**:
   - Always stop the native L3 engine **before** calling `unregisterProxyHub(session)`.
   - `unregisterProxyHub(session)` defaults to `{ closeTunFd: false }` to avoid double-closing an fd owned by the native engine. Pass `{ closeTunFd: true }` if the native engine does not close `tunFd` itself.
6. **Hot rebind**: If ProxyHub's `:vpn` process restarts and changes its local UDP port, `VirtualTunBridge` rebinds automatically; the host's `tunFd` remains valid and must not be recreated.

---

## 5. Minimal Integration Skeleton

```ts
import common from '@ohos.app.ability.common';
import {
  checkProxyHub,
  openProxyHub,
  registerProxyHubL3Tun,
  unregisterProxyHub,
  ProxyHubSession
} from '@proxyhub/keepalive';

export async function startL3(context: common.UIAbilityContext): Promise<ProxyHubSession> {
  const status = await checkProxyHub();
  if (!status.installed) {
    throw new Error('ProxyHub not installed');
  }
  if (!status.running) {
    const ready = await openProxyHub(context, { autoStartVpn: true, waitReadyTimeoutMs: 5000 });
    if (!ready.running) {
      throw new Error('ProxyHub not running');
    }
  }
  return await registerProxyHubL3Tun(context, {
    displayName: 'MyApp',
    tunIp: '10.144.144.2',
    mtu: 1500,
    bypassMode: 'self_protect',
    routes: [{ cidr: '10.144.144.0/24', action: 'proxy' }],
    onNetworkChange: (net, prev) => {
      if (prev && prev.netId !== net.netId && net.netId > 0) {
        // Trigger native engine reconnect on physical network switch
      }
    }
  });
}

export async function stopL3(session: ProxyHubSession): Promise<void> {
  // 1. Stop native engine first
  // 2. Unregister (set closeTunFd: true if native engine does not close tunFd)
  await unregisterProxyHub(session, { closeTunFd: false });
}
```
