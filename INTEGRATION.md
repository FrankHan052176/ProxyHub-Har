# ProxyHub 三方 App 快速接入指南（HarmonyOS API 26+）

本文档面向需要接入 **ProxyHub** 的三方 HarmonyOS Stage 应用开发者。通过引入 `@proxyhub/keepalive` HAR，三方 App 无需硬编码端口、无需向 ProxyHub 预先申请白名单，即可在 **5 分钟内** 完成：

1. **自动发现 ProxyHub 实时端口**：通过 HarmonyOS 26+ `DataShare`（`SHARED_CONFIG`, `allowList: ['all']`）自动读取 `datashareproxy://top.frankhan.proxyhub/proxyhub/endpoint`；
2. **两种代理上游接入模式**：
   - **`l3_tun`（L3 虚拟 TUN 直通，推荐用于 TUN-only 引擎）**：内置 `libproxyhub_vtun.so`（`VirtualTunBridge`），调用 `client.openVirtualTun()` 直接获取标准 POSIX `int tunFd`，零 SOCKS5 服务端、零 `SOCK_RAW` 权限，直接喂给 **EasyTier / WireGuard / OpenVPN / ZeroTier / Sing-box TUN** 等任意 L3 引擎；
   - **`socks5` / `direct`**：由 ProxyHub 统一将命中 `proxy` 路由的 TCP 流量转发到三方 App 本地 SOCKS5 监听端口；
3. **两种防回环模式（`bypassMode`）与零 VPN 重启**：支持默认的 `'blocked_app'` 与自保护 `'self_protect'`（配合 HarmonyOS NDK `OH_NetConn_BindSocket` 绑定物理网卡，实现客户端接入/断连时 ProxyHub VPN **零重启**）；
4. **注册路由表、DNS 上游、DNS 规则与优先级**：支持固定 `0.0.0.0/0` 零重启路由分发、MagicDNS / 自定义 DNS（`suffix` 委派至 `127.0.0.1:<port>` 与 `L3_TUN` 内部上游 DNS 转发），并支持运行期动态 `upsertDnsRules` / `removeDnsRules`；
5. **心跳租约与自动撤回**：默认 `20s` 心跳 / `75s` 租约超时，停止发送心跳或主动断开连接后，ProxyHub 自动撤回该 App 注入的全部路由与 DNS 规则；
6. **非 PC 商用机后台低功耗保活**：内置 `DATA_TRANSFER` 长时任务 + `< 10 min` 实况窗进度刷新 + 30s 半窗自适应回环补流 + L3 流量自动计入，并支持 `onAppBackground()` / `onAppForeground()` 抑制后台冗余 UI 回调与 `heartbeat_ack` 零 `JSON.parse()` 快路径（已在 MatePad 7.0.0.111 息屏放电 11 分钟实测通过）。

---

## 1. 引入 HAR 依赖

将已编译的 HAR 产物复制到你的工程（例如 `libs/keepalive.har`），在模块级 `entry/oh-package.json5` 中添加依赖：

```json5
{
  "dependencies": {
    "@proxyhub/keepalive": "file:./libs/keepalive.har"
  }
}
```

然后执行 `ohpm install`。（HAR 已内置 `arm64-v8a/libproxyhub_vtun.so`，宿主工程无需额外配置 CMake。）

> 获取方式：可直接从 [GitHub Releases](https://github.com/FrankHan052176/ProxyHub-Har/releases) 下载预编译 `keepalive.har`，或参考 [`README.md`](./README.md) 从源码执行 `hvigorw assembleHar` 后在 `keepalive/build/default/outputs/default/keepalive.har` 获取。

---

## 2. 配置 `module.json5`

HAR 已内置声明 `ohos.permission.INTERNET` 与 `ohos.permission.KEEP_BACKGROUND_RUNNING`（DataShare 读取与 `VirtualTunBridge` 无需额外权限，无需申请 `SOCK_RAW` 或系统 `vpnExtension`）。  
宿主只需在持有连接的 `UIAbility` 中补充 `backgroundModes: ["dataTransfer"]`：

```json5
{
  "module": {
    "abilities": [
      {
        "name": "EntryAbility",
        "srcEntry": "./ets/entryability/EntryAbility.ets",
        "backgroundModes": [
          "dataTransfer"
        ]
      }
    ]
  }
}
```

---

## 3. L3 虚拟 TUN 模式接入（EasyTier / WireGuard / OpenVPN / Sing-box TUN）

当三方引擎（例如 EasyTier、WireGuard、OpenVPN、ZeroTier、Sing-box TUN）本身只吃一个 POSIX `int tunFd`（读写裸 IPv4/IPv6 包），且在 HarmonyOS 上没有独立 `/dev/net/tun` 权限时，使用 `upstream.type = 'l3_tun'` + `client.openVirtualTun()`：

### 工作原理说明

1. **标准 `int tunFd` 语义**：`client.openVirtualTun()` 在 Native C++ 层创建 `AF_UNIX` `SOCK_DGRAM` socketpair，并返回标准 POSIX 文件描述符 `tunFd`（可直接 `read()` / `write()` / `poll()` / `epoll()` 完整 L3 IP 包），后台 C++ 线程通过 `127.0.0.1` UDP（4 字节大端 `sessionToken` 帧头 + 4 字节 30s 动态保活 Hello）与 ProxyHub 的 `TunEngine` 双向桥接；未绑定远端端口时线程在 `poll(-1)` 完全休眠，`rebindRemote()` / `close()` 通过 `wakeupPipe` 立即唤醒。
2. **`tunIp` SNAT / DNAT 地址映射**：三方 App 可通过 `upstream.tunIp` 声明自己的虚拟网段地址（如 `'10.144.144.2'`）；ProxyHub `TunEngine` 会在系统物理 TUN 与虚拟 L3 会话之间完成无状态 1:1 SNAT/DNAT 转换（发往三方引擎的报文源地址映射为 `clientTunIp`，回包目的地址还原为设备真实 TUN IP），三方引擎内部看到的就是自己配置的 `tunIp`，无需修改对端组网协议。
3. **双向 ICMP / `ping` 支持**：设置 `respondIcmp: true` 后，不仅支持设备端 `ping` 虚拟网段对端，也支持远端节点反向 `ping` 本机 `tunIp`，ICMP Echo Request / Reply 沿 L3 隧道双向透传。
4. **L3 入站 TCP 本地回环转发（`inboundLocalProxy: true`）**：当远端对等节点主动连接本机虚拟 IP 的本地 TCP 服务（如鸿蒙无线调试 `hdcd`、本地文件共享/SSH/HTTP 服务等）时，普通系统服务进程（如 `shell` UID 2000）可能被系统 VPN 路由隔离导致回包无法经 `vpn-tun` 返回；开启 `upstream.inboundLocalProxy: true`（默认 `false`）后，ProxyHub 会在 `TunEngine` 内部以零额外内存的独立 `lwIP` 网卡自动承接入站纯 `SYN` 流并回环转发至 `127.0.0.1:<dstPort>`，同时自动放行本机出站回包并硬阻断端口 `0`、ProxyHub 控制面 WebSocket 端口与 L3 UDP 交换端口。
5. **断线热重绑（`l3_tun_ready`）**：当 ProxyHub VPN 启动或异常重启分配了新的 `udpPort` / `sessionToken` 时，ProxyHub 会推送 `{"type":"l3_tun_ready","l3Tun":{...}}`，`ProxyHubClient` 会自动调用底层 `rebindRemote()` 并立即唤醒发送 4 字节 Hello 握手，**三方引擎持有的 `tunFd` 无需关闭或重建**。
6. **后台保活流量联动**：心跳定时器会自动采集 `VirtualTunBridge` 的 `rxBytes + txBytes` 增量并按 1 秒桶聚合计入 `reportBusinessBytes()`，L3 隧道有真实流量时自动停止空闲补流并省略空 `pad` 字段。

### 完整可复制示例（`l3_tun`）

```ts
import common from '@ohos.app.ability.common';
import {
  L3TunSessionInfo,
  ProxyHubClient,
  ProxyHubClientEvent,
  ProxyHubClientSnapshot,
  VirtualTunBridgeStats
} from '@proxyhub/keepalive';

export class MyL3VpnConnector {
  private client: ProxyHubClient | undefined = undefined;
  private tunFd: number = -1;

  async start(context: common.UIAbilityContext): Promise<void> {
    const iconBytes: Uint8Array = await context.resourceManager.getMediaContent($r('app.media.app_icon').id);

    this.client = new ProxyHubClient(context, {
      displayName: 'EasyTier-Harmony',
      iconBytes: iconBytes,
      priority: 100,
      // 原生引擎已通过 OH_NetConn_BindSocket 绑定物理网络时可设 'self_protect'，实现零 VPN 重启
      bypassMode: 'self_protect',

      heartbeatIntervalMs: 20000,
      heartbeatTimeoutMs: 75000,

      // 使用 L3 虚拟 TUN 上游（无需本地 SOCKS5 服务端）
      upstream: {
        type: 'l3_tun',
        tunIp: '10.144.144.2',   // 三方虚拟网口 IP，ProxyHub 自动完成 SNAT/DNAT
        mtu: 1500,
        respondIcmp: true,       // 开启双向 ICMP / ping 透传
        inboundLocalProxy: true  // 可选：允许远端节点经虚拟 IP 入站访问本机 TCP 端口（如无线调试 hdcd），默认 false
      },

      routes: [
        { cidr: '10.144.144.0/24', action: 'proxy', comment: '虚拟组网网段走 L3 TUN' },
        { cidr: '192.168.0.0/16', action: 'direct', comment: '局域网直连' }
      ],

      dns: {
        servers: ['10.144.144.1:53'],
        rules: [
          {
            id: 'mesh-suffix',
            match: 'suffix',
            pattern: 'easytier.internal',
            action: 'upstream',
            dnsServer: '10.144.144.1:53',
            comment: '组网内网域名'
          }
        ]
      },

      keepAliveEnabled: true,
      notification: {
        title: '虚拟组网运行中',
        fileName: 'L3 TUN 已连接 ProxyHub',
        refreshIntervalMs: 120000
      },

      onEvent: (ev: ProxyHubClientEvent): void => {
        console.info(`[ProxyHub] ${ev.type}: ${ev.message}`);
        if (ev.type === 'l3_tun_ready') {
          const info: L3TunSessionInfo | undefined = this.client?.getL3TunSessionInfo();
          console.info(`[ProxyHub] L3 TUN ready: clientIp=${info?.clientTunIp} hubIp=${info?.hubTunIp} port=${info?.udpPort}`);
        }
      },
      onStateChange: (snap: ProxyHubClientSnapshot): void => {
        console.info(`[ProxyHub] connected=${snap.connected} tunFd=${snap.l3TunFd} udpPort=${snap.l3TunUdpPort}`);
      }
    });

    // 1) 获取标准 POSIX int tunFd（可在 start() 前或后调用；收到 l3_tun_ready 时自动绑定/重绑）
    this.tunFd = this.client.openVirtualTun(1500);

    // 2) 将 this.tunFd 传给三方 C/Rust/Go 引擎（如 easytier_start_with_tun_fd(this.tunFd)）
    // myNativeVpnCore.startWithTunFd(this.tunFd, '10.144.144.2', 1500);

    // 3) 连接 ProxyHub 并注册 L3 TUN 上游、路由与 DNS 策略
    await this.client.start();
  }

  /** 务必在宿主 UIAbility.onBackground() 中调用，抑制后台期间的常规心跳/实况窗 UI 快照唤醒 */
  onBackground(): void {
    this.client?.onAppBackground();
  }

  /** 务必在宿主 UIAbility.onForeground() 中调用，恢复前台状态通知并在需要时补申 DATA_TRANSFER 任务 */
  onForeground(): void {
    this.client?.onAppForeground();
  }

  /** 查看 L3 虚拟 TUN 桥接实时收发包统计 */
  readStats(): VirtualTunBridgeStats | undefined {
    return this.client?.getVirtualTunStats();
  }

  /** 停止隧道：先停三方引擎，再 stop() 撤回策略并关闭桥接线程 */
  async stop(): Promise<void> {
    // myNativeVpnCore.stop();
    if (this.client !== undefined) {
      await this.client.stop();
      // 若三方引擎未主动 close(tunFd)，可显式传 true 由 HAR 关闭；若三方引擎已关闭 tunFd，请勿传 true 避免二次 close
      this.client.closeVirtualTun(false);
      this.client = undefined;
      this.tunFd = -1;
    }
  }
}
```

---

## 4. SOCKS5 模式接入（五步快速接入，零端口硬编码）

```ts
import common from '@ohos.app.ability.common';
import {
  ProxyHubClient,
  ProxyHubClientEvent,
  ProxyHubClientSnapshot
} from '@proxyhub/keepalive';

export class MyProxyConnector {
  private client: ProxyHubClient | undefined = undefined;

  async connect(context: common.UIAbilityContext): Promise<void> {
    // 可选：读取自身应用图标字节（PNG/JPEG/WebP/SVG，建议 <= 64 KB），便于用户在 ProxyHub 中辨别不同三方 App
    const iconBytes: Uint8Array = await context.resourceManager.getMediaContent($r('app.media.app_icon').id);

    this.client = new ProxyHubClient(context, {
      // 1) 基本身份、图标与优先级（数值越高越优先；ProxyHub 内置规则优先级为 0）
      displayName: 'MyCorpProxy',
      iconBytes: iconBytes,
      priority: 100,

      // 2) ProxyHub 每次启动会随机分配空闲端口并写入 DataShare；不传 endpoint 即可自动发现实时端口
      //    如使用自定义包名的 ProxyHub，可指定 hubBundleName: 'com.your.proxyhub'

      // 3) 心跳与租约超时（若心跳停止超过 heartbeatTimeoutMs，ProxyHub 自动撤回全部路由与 DNS 规则）
      heartbeatIntervalMs: 20000,
      heartbeatTimeoutMs: 75000,

      // 4) 本 App 提供的代理上游（当路由 action='proxy' 时，ProxyHub 会通过该 SOCKS5 上游转发 TCP 流量）
      upstream: {
        type: 'socks5',
        host: '127.0.0.1',
        port: 10808
      },

      // 5) 贡献的 CIDR 路由表（按 优先级降序 -> 最长前缀匹配 生效）
      routes: [
        { cidr: '10.20.0.0/16', action: 'proxy', comment: '企业内网段' },
        { cidr: '192.168.0.0/16', action: 'direct', comment: '局域网直连' },
        { cidr: '203.0.113.0/24', action: 'reject', comment: '阻断测试网段' }
      ],

      // 6) 贡献的 DNS 上游与 DNS 劫持/分流规则（同优先级下 exact > suffix > keyword）
      dns: {
        servers: ['10.20.0.53:53'],
        rules: [
          {
            id: 'corp-suffix',
            match: 'suffix',
            pattern: 'corp.internal',
            action: 'upstream',
            dnsServer: '10.20.0.53:53',
            comment: '企业内网域名走内网 DNS'
          },
          {
            id: 'corp-portal',
            match: 'exact',
            pattern: 'portal.corp.internal',
            action: 'static',
            answerIp: '10.20.1.9',
            comment: '静态 A 记录'
          },
          {
            id: 'corp-block-ad',
            match: 'keyword',
            pattern: 'track-ads',
            action: 'block',
            comment: '返回 NXDOMAIN 拦截'
          }
        ]
      },

      // 7) 商用机 DATA_TRANSFER 实况窗配置（刷新周期严格 < 10 min，建议 60s~180s）
      //    若三方 App 运行在 PC / 平板电脑模式且已自带系统托盘保活，可传 keepAliveEnabled: false 跳过长时任务
      keepAliveEnabled: true,
      notification: {
        title: 'MyCorpProxy 隧道运行中',
        fileName: '已接入 ProxyHub 策略路由',
        refreshIntervalMs: 120000
      },

      onEvent: (ev: ProxyHubClientEvent): void => {
        console.info(`[ProxyHub] ${ev.type}: ${ev.message}`);
      },
      onStateChange: (snap: ProxyHubClientSnapshot): void => {
        console.info(`[ProxyHub] connected=${snap.connected} endpoint=${snap.endpoint} via=${snap.discoveredVia}`);
      }
    });

    // 自动执行：启动 DATA_TRANSFER 实况窗 -> DataShare 发现端口 -> 连接 WebSocket -> 注册路由与 DNS -> 启动心跳
    await this.client.start();
  }

  /** 建议在宿主 UIAbility.onBackground() / onForeground() 成对调用 */
  onBackground(): void {
    this.client?.onAppBackground();
  }

  onForeground(): void {
    this.client?.onAppForeground();
  }

  /** 运行期动态写入或覆盖 DNS 规则（无需重连） */
  async addDynamicDnsRule(domain: string, ip: string): Promise<void> {
    if (this.client === undefined) {
      return;
    }
    await this.client.upsertDnsRules([
      {
        id: `dyn-${domain}`,
        match: 'exact',
        pattern: domain,
        action: 'static',
        answerIp: ip,
        comment: '业务动态写入'
      }
    ]);
  }

  /** 运行期按规则 ID 移除动态 DNS 规则 */
  async removeDynamicDnsRule(ruleId: string): Promise<void> {
    if (this.client === undefined) {
      return;
    }
    await this.client.removeDnsRules([ruleId]);
  }

  /** 若宿主有真实代理流量，定期上报字节数可让空闲补流自动降为 0 */
  onProxyBytesTransferred(bytes: number): void {
    this.client?.reportBusinessBytes(bytes);
  }

  /** 主动断开：发送 unregister 立即撤回全部路由与 DNS 规则，并停止后台任务 */
  async disconnect(): Promise<void> {
    if (this.client !== undefined) {
      await this.client.stop();
      this.client = undefined;
    }
  }
}
```

---

## 5. 仅做端口发现（自定义协议 / 调试场景）

如果宿主希望先探测 ProxyHub 是否已运行或单独获取监听端口，可直接调用 `discoverProxyHubEndpoint` 与 `watchProxyHubEndpoint`：

```ts
import { discoverProxyHubEndpoint, watchProxyHubEndpoint } from '@proxyhub/keepalive';

const ep = await discoverProxyHubEndpoint(); // 默认查 top.frankhan.proxyhub
// ep = { host: '127.0.0.1', port: 33771, wsUrl: 'ws://127.0.0.1:33771', protocol: 'proxyhub/v1', via: 'datashare_direct', ... }

const unwatch = await watchProxyHubEndpoint((next) => {
  console.info(`ProxyHub 端口更新为: ${next.wsUrl}`);
});
```

---

## 6. 策略合并、优先级与自动撤回规则

| 维度 | 生效规则 |
| --- | --- |
| **防回环模式（`bypassMode`）** | `'blocked_app'`（默认）会将 `clientId` 加入 `VpnConfig.blockedApplications`，客户端上下线会触发 VPN 重建；`'self_protect'` 表示客户端已自行保护底层出站 socket（如调用 HarmonyOS NDK `OH_NetConn_BindSocket` 绑定物理默认网络），ProxyHub 不再将其加入 `blockedApplications`，实现 **零 VPN 重启**。 |
| **固定 `0.0.0.0/0` 零重启路由** | 当存在 `0.0.0.0/0` 默认路由（或 `vpnCidrs` 保持恒定）且客户端采用 `bypassMode: 'self_protect'` 时，系统 `VpnConfig` 的路由与绕过列表签名在客户端增删或策略变更时保持不变，ProxyHub 仅通过 `PolicyTable::updateFromText()` 将新路由与 DNS 规则热推送到 C++ `TunEngine`，全程 **零 TUN 重建、零断流**。 |
| **路由匹配** | 按 `(priority DESC, prefixLength DESC)` 裁决；高优先级 App 优先，同优先级按 CIDR 最长前缀匹配（`/32 > /24 > /16 > /0`）；未命中走物理网卡直连。 |
| **DNS 规则匹配** | 按 `(priority DESC, matchRank DESC, patternLength DESC)` 裁决（`exact > suffix > keyword`）；内置规则优先级为 `0`，三方 App 传入 `priority > 0` 即可覆盖内置规则。 |
| **MagicDNS / 自定义 DNS** | 支持两种模式：① `suffix` 委派至本地回环端口（如 `{ match: 'suffix', pattern: 'et.net', action: 'upstream', dnsServer: '127.0.0.1:<port>' }`），由三方本地 MagicDNS 解析器直接应答；② `L3_TUN` 内部上游转发（`dnsServer` 设为虚拟网段内网 DNS 如 `10.144.144.1:53` 且该网段路由为 `proxy`），由 ProxyHub 转发至虚拟网内部 DNS 或经 `L3_TUN` 隧道完成解析。 |
| **默认 DNS 上游** | 未命中具体 DNS 规则时，使用当前最高优先级在线 App 提供的 `dns.servers`，否则回退到 ProxyHub 默认上游（`223.5.5.5:53`、`119.29.29.29:53`）。 |
| **L3 TUN 会话重绑** | ProxyHub VPN 重启或切换 `udpPort` 时推送 `l3_tun_ready`，`ProxyHubClient` 自动重绑底层 UDP 目标并唤醒工作线程发送 4 字节 `[sessionToken]` Hello 握手，三方持有的 `tunFd` 保持不断开。 |
| **L3 入站 TCP 本地转发** | 开启 `upstream.inboundLocalProxy: true` 时，发往 `clientTunIp` 的入站纯 `SYN` TCP 连接将自动转接至 `127.0.0.1:<dstPort>`（默认关闭；自动阻断端口 `0`、ProxyHub 控制端口与 L3 UDP 端口；策略撤回或关闭开关时立即 `RST` 清理活跃连接）。 |
| **主动断连撤回** | 调用 `client.stop()` 发送 `unregister`，ProxyHub 立即撤回该客户端全部路由、DNS 上游与 DNS 规则，并热推送到 C++ TUN 引擎，同时停止 `VirtualTunBridge` 后台线程。 |
| **异常断开撤回** | 三方进程崩溃、被强杀或 WebSocket 断开时，ProxyHub 在 `close` 回调中立即撤回其全部规则。 |
| **心跳超时撤回** | 即使 TCP 连接未断开，只要超过 `heartbeatTimeoutMs` 未收到 `heartbeat`，ProxyHub 的 3s 租约看门狗将自动撤回该客户端全部规则。 |

### 6.1 `bypassMode: 'self_protect'` 与 `OH_NetConn_BindSocket` 零重启说明

- HarmonyOS `VpnConnection.create(config)` 仅在创建 TUN 时静态生效 `blockedApplications` 与路由前缀列表。因此传统 `'blocked_app'` 模式下，每当一个三方 App 接入或断开，ProxyHub 都必须销毁并重建 TUN 接口，导致设备上其他已建立连接短暂中断。
- 若三方引擎（如 EasyTier / WireGuard / 自研 Rust 或 C++ 网络栈）能在创建外层穿透 / 控制面 socket 后，通过 HarmonyOS Network Kit NDK **`OH_NetConn_BindSocket(sockFd, &defaultPhysicalNetHandle)`** 将外层 socket 显式绑定到物理默认网络（非 VPN 网卡），即可在应用层彻底阻断路由回环。
- 此时在 `ProxyHubClientConfig` 中传入 `bypassMode: 'self_protect'`（`register` / `update_policy` 帧会自动携带并在 `register_ack` / `policy_ack` / `update_policy_ack` 中同步回显，同时写入 `snapshot.bypassMode`），再配合固定的 `0.0.0.0/0` VPN 接管路由表，即可做到 **App 启动、切网、热更新策略、退出全过程 ProxyHub VPN 零重启**。

### 6.2 MagicDNS / 自定义 DNS 接入示例（`suffix` 委派至 `127.0.0.1:<port>` 与 `L3_TUN` 内部上游转发）

```ts
// 场景 A：将 *.et.net / *.ts.net 等 MagicDNS 后缀委派给本机监听的 127.0.0.1:<port> 解析器
await client.upsertDnsRules([
  {
    id: 'magicdns-local',
    match: 'suffix',
    pattern: 'et.net',
    action: 'upstream',
    dnsServer: '127.0.0.1:10053',
    comment: 'MagicDNS 交由本地回环 DNS 服务解析'
  }
]);

// 场景 B：将内网后缀直接转发到 L3_TUN 虚拟网段内部 DNS（如 10.144.144.1:53）
await client.updatePolicy(
  [{ cidr: '10.144.144.0/24', action: 'proxy', comment: 'L3 虚拟网段' }],
  {
    servers: ['10.144.144.1:53'],
    rules: [
      {
        id: 'l3-internal-dns',
        match: 'suffix',
        pattern: 'mesh.internal',
        action: 'upstream',
        dnsServer: '10.144.144.1:53',
        comment: 'L3_TUN 内部上游 DNS 转发'
      }
    ]
  }
);
```

### 6.3 前后台生命周期与低唤醒优化（`onAppBackground()` + `onAppForeground()`）

在 `UIAbility.onBackground()` 中调用 `client.onAppBackground()`，在 `UIAbility.onForeground()` 中调用 `client.onAppForeground()`：
- **后台期**：`ProxyHubClient` 与 `ProxyKeepAliveManager` 切换为低唤醒模式——跳过每次心跳发送与 `liveview_refreshed` 的 `onStateChange` UI 快照推送；`heartbeat_ack` 走 `{"type":"heartbeat_ack"` 字符串前缀快路径，完全跳过 10 KB `JSON.parse()` 对象分配；字节采样按 1 秒桶聚合并即时淘汰过期样本；`VirtualTunBridge` 未绑定远端时在 `poll(-1)` 完全休眠，绑定后按 30s 周期发送 Hello 保活（远低于 ProxyHub 120s 空闲超时）。
- **切回前台**：`onAppForeground()` 恢复 UI 通知、立刻触发一次 `onStateChange` 让界面同步最新连接/计数状态，并在 `DATA_TRANSFER` 被系统延后或取消时自动补申。

---

## 7. 常见问题排查

- **`未发现 ProxyHub 共享配置 (datashareproxy://.../proxyhub/endpoint)`**：ProxyHub 尚未启动，或传入的 `hubBundleName` 与实际安装的 ProxyHub 包名不一致。
- **`DATA_TRANSFER 暂未拉起 (keepalive_deferred)`**：若应用在后台启动 `client.start()` 被系统限制拉起长时任务，请确保在 `UIAbility.onForeground()` 中调用 `client.onAppForeground()`，切回前台时将自动补申。
- **`l3_tun` 模式下 `tunFd` 生命周期归属**：`closeVirtualTun(false)`（`stop()` 默认行为）只关闭桥接线程与内部 UDP socket，不强行关闭调用方持有的 `tunFd`，防止三方 C/Rust/Go VPN 引擎在清理时重复 `close()`；若调用方自身不会关闭 `tunFd`，请显式调用 `client.closeVirtualTun(true)`。
- **息屏心跳误超时**：HarmonyOS 息屏深度睡眠会拉长 JS 定时器（实测 `15s` 可能拉长至 `~35s`），建议保持默认 `heartbeatIntervalMs: 20000`、`heartbeatTimeoutMs: 75000`（不低于 45s）；系统按 60s 周期检测 `>= 16,000 B` UID 流量，30s 半窗 + 10 KB 往返补流可确保即使定时器拉长 1.5–2 倍仍稳定留存。
- **实况窗刷新周期**：严格限制在 `15_000..300_000 ms`（默认 `120_000 ms`），即使息屏定时器拉长 2 倍也远低于 ANS 10 分钟通知超时上限。
