# @proxyhub/keepalive (ProxyHub Third-Party Client HAR)

面向接入 ProxyHub 的鸿蒙三方 App（手机 / 平板 / 2in1 通用）的一体化接入与 L3 虚拟 TUN 桥接共享包（HAR）。

> **三方 App 快速接入完整文档**：请直接阅读 [`INTEGRATION.md`](./INTEGRATION.md)（包含 `l3_tun` 零 SOCKS5 直通 `int tunFd` 示例、HarmonyOS 26+ DataShare 零端口硬编码自动发现、路由/DNS/优先级注册、动态写入 DNS 规则、心跳租约与断连自动撤回的完整可复制示例）。

## 核心能力

基于 HarmonyOS API 26+，提供以下三方接入能力：

1. **HarmonyOS 26+ DataShare 自动发现端口与策略注册（`discoverProxyHubEndpoint` / `ProxyHubClient`）**：
   - 默认读取 `datashareproxy://top.frankhan.proxyhub/proxyhub/endpoint`（`SHARED_CONFIG`, `allowList: ['all']`），无需硬编码端口或预配置白名单；
   - 支持 `bypassMode: 'self_protect' | 'blocked_app'`：原生核心通过 HarmonyOS NDK `OH_NetConn_BindSocket` 自绑定物理网络时可设为 `'self_protect'`，搭配固定 `0.0.0.0/0` 路由实现接入、策略热更新与断连全过程 **零 VPN 重启**；
   - 注册路由表、DNS 上游、MagicDNS / 自定义 DNS 规则（支持 `suffix` 委派至本地 `127.0.0.1:<port>` 与 `L3_TUN` 内部上游 DNS 转发）与优先级，支持运行期动态 `upsertDnsRules` / `removeDnsRules`；
   - 默认心跳租约与断连清理：主动断连或心跳超时即由 ProxyHub 自动撤回该应用注入的全部路由与 DNS 规则。
2. **Native C++17 `VirtualTunBridge`（`arm64-v8a/libproxyhub_vtun.so` + `l3_tun`）**：
   - 调用 `client.openVirtualTun()` 即可获得标准 POSIX `int tunFd`（`AF_UNIX SOCK_DGRAM` socketpair），直接喂给 EasyTier、WireGuard、OpenVPN、ZeroTier、Sing-box TUN 等任意 L3 VPN 引擎，零 SOCKS5 服务端、零 `SOCK_RAW` 权限；
   - 支持 **`upstream.inboundLocalProxy: true`（L3 入站 TCP 自动本地回环转发）**：远端节点发往虚拟 IP 的入站 TCP 连接（如鸿蒙无线调试 `hdcd` 动态端口或本机调试/共享服务）由 ProxyHub 自动转发至本机 `127.0.0.1:<port>`，绕过系统 VPN 回包路由隔离，同时硬阻断 ProxyHub 控制面端口与 L3 UDP 交换端口；
   - 后台 C++ `poll()` 线程通过 `127.0.0.1` UDP 与 ProxyHub `TunEngine` 双向收发裸 IP 报文，支持 `l3_tun_ready` 端口热重绑且无需关闭重建 `tunFd`。
3. **前后台状态同步与低功耗管理**：
   - 支持在宿主 `UIAbility.onBackground()` / `UIAbility.onForeground()` 中成对调用 `onAppBackground()` 与 `onAppForeground()`，在退后台期间抑制冗余 UI 快照回调、切回前台后即时同步状态。

## 宿主应用配置要求

1. 在宿主 HAP 的 `module.json5` 中声明权限与后台运行模式：

```json5
{
  "module": {
    "abilities": [
      {
        "name": "EntryAbility",
        "backgroundModes": ["dataTransfer"]
      }
    ],
    "requestPermissions": [
      { "name": "ohos.permission.INTERNET" },
      { "name": "ohos.permission.KEEP_BACKGROUND_RUNNING" }
    ]
  }
}
```

2. 在宿主 `oh-package.json5` 中引入构建产物 `keepalive.har`：

```json5
{
  "dependencies": {
    "@proxyhub/keepalive": "file:./libs/keepalive.har"
  }
}
```

3. 在 UIAbility / 服务中连接 ProxyHub（完整 `l3_tun` / `socks5` 接入示例见 [`INTEGRATION.md`](./INTEGRATION.md)）：

```ts
import { ProxyHubClient } from '@proxyhub/keepalive';

const client = new ProxyHubClient(context, {
  displayName: 'MyL3App',
  priority: 100,
  bypassMode: 'self_protect',
  upstream: {
    type: 'l3_tun',
    tunIp: '10.144.144.2',
    mtu: 1500,
    respondIcmp: true
  },
  routes: [
    { cidr: '10.144.144.0/24', action: 'proxy', comment: '虚拟组网网段' }
  ],
  notification: {
    title: 'MyL3App 运行中',
    fileName: '已接入 ProxyHub'
  }
});

const tunFd: number = client.openVirtualTun(1500);
// 将 tunFd 交给原生 VPN / 组网核心
await client.start();
```

## 获取或构建 HAR

### 方式一：直接下载预编译产物（推荐）

前往本仓库 [GitHub Releases](https://github.com/FrankHan052176/ProxyHub-Har/releases) 下载对应版本的 `keepalive.har`（已内置 `arm64-v8a/libproxyhub_vtun.so`），放到宿主工程的 `entry/libs/keepalive.har` 并在 `oh-package.json5` 中引用即可。

### 方式二：从源码自行构建

要求安装 HarmonyOS Command Line Tools（API 26+，设置 `HARMONY_CLT` 指向工具链根目录）：

```bash
export HARMONY_CLT=/path/to/command-line-tools
export DEVECO_SDK_HOME="$HARMONY_CLT/sdk"
export PATH="$HARMONY_CLT/bin:$HARMONY_CLT/tool/node/bin:$PATH"

ohpm install --all
hvigorw assembleHar --mode module -p module=keepalive@default -p product=default -p buildMode=release --no-daemon
```

产物位于：`keepalive/build/default/outputs/default/keepalive.har`（内置 `arm64-v8a/libproxyhub_vtun.so`）。

## 许可证

本项目采用 [Apache License 2.0](./LICENSE) 开源许可。
