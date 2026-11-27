# @proxyhub/keepalive (ProxyHub Third-Party Client & Keep-Alive HAR)

面向接入 ProxyHub 的鸿蒙三方 App（手机 / 平板 / 2in1 通用）的一体化接入、L3 虚拟 TUN 桥接与后台保活静态共享包（HAR）。

> **三方 App 快速接入完整文档**：请直接阅读 [`INTEGRATION.md`](./INTEGRATION.md)（包含 `l3_tun` 零 SOCKS5 直通 `int tunFd` 示例、HarmonyOS 26+ DataShare 零端口硬编码自动发现、路由/DNS/优先级注册、动态写入 DNS 规则、心跳租约与断连自动撤回的完整可复制示例）。

## 打包机制说明

基于商用 HarmonyOS 7（Phone/Tablet，API 26）实测，打包五项核心能力：

0. **HarmonyOS 26+ DataShare 自动发现端口与策略注册（`discoverProxyHubEndpoint` / `ProxyHubClient`）**：
   - 默认读取 `datashareproxy://top.frankhan.proxyhub/proxyhub/endpoint`（`SHARED_CONFIG`, `allowList: ['all']`），无需硬编码端口或预配置白名单；
   - 支持 `bypassMode: 'self_protect' | 'blocked_app'`：原生核心通过 HarmonyOS NDK `OH_NetConn_BindSocket` 自绑定物理网络时可设为 `'self_protect'`，搭配固定 `0.0.0.0/0` 路由实现接入/策略变更/断连全过程 **零 VPN 重启**；
   - 注册路由表、DNS 上游、MagicDNS / 自定义 DNS 规则（支持 `suffix` 委派至本地 `127.0.0.1:<port>` 与 `L3_TUN` 内部上游 DNS 转发）与优先级，支持动态 `upsertDnsRules` / `removeDnsRules`，主动断连或心跳超时即由 ProxyHub 自动撤回规则。
1. **Native C++17 `VirtualTunBridge`（`arm64-v8a/libproxyhub_vtun.so` + `l3_tun`）**：
   - 调用 `client.openVirtualTun()` 即可获得标准 POSIX `int tunFd`（`AF_UNIX SOCK_DGRAM` socketpair），直接喂给 EasyTier、WireGuard、OpenVPN、ZeroTier、Sing-box TUN 等任意 L3 VPN 引擎，零 SOCKS5 服务端、零 `SOCK_RAW` 权限；
   - 支持 **`upstream.inboundLocalProxy: true`（L3 入站 TCP 自动本地回环转发）**：远端节点发往虚拟 IP 的入站 TCP 连接（如鸿蒙无线调试 `hdcd` 动态端口或本机调试/共享服务）由 ProxyHub 自动转发至本机 `127.0.0.1:<port>`，绕过系统 VPN 回包路由隔离，同时硬编码阻断 ProxyHub 控制面端口与 L3 UDP 交换端口；
   - 后台 C++ `poll()` 线程通过 `127.0.0.1` UDP 与 ProxyHub `TunEngine` 双向收发 `[4B sessionToken BE][raw IP packet]`：未绑定远端时以 `poll(-1)` 完全休眠，`rebindRemote()` / `close()` 通过 `wakeupPipe` 立即唤醒并发送 4 字节 Hello 握手，已绑定后采用 `30s` 动态保活间隔（对应 Hub `120s` 空闲超时），并将 socket 缓冲区收紧为 `512 KB`（回退 `256 KB`）；
   - 心跳定时器按 1 秒桶聚合统计 `getVirtualTunStats()` 的 `rxBytes + txBytes` 增量并计入 `DATA_TRANSFER` 流量统计。
2. **`DATA_TRANSFER` 长时任务与前后台低功耗生命周期**：
   - 使用 `backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], wantAgent)` 获取 `notificationId` 与 `continuousTaskId`；
   - 监听 `continuousTaskCancel`、`continuousTaskActive` 及可选的 `continuousTaskSuspend`（默认关闭以免改变系统首次失败策略），支持在 `UIAbility.onBackground()` / `UIAbility.onForeground()` 中成对调用 `onAppBackground()` 与 `onAppForeground()`，在后台抑制冗余 `onStateChange` UI 刷新、切回前台时立即同步状态并自动补申被延后或取消的 `DATA_TRANSFER` 任务。
3. **实况窗 / 进度通知周期刷新（严格 `< 10 min`）**：
   - 复用 `task.notificationId`，通过 `notificationManager.publish`（`SlotType.LIVE_VIEW` + `NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW` + `downloadTemplate`）按配置周期（默认 2 分钟，允许 `15s..5min`，适配息屏定时器拉长）真实刷新连接状态与当前流量速率；
   - 进度值始终保持在 `1..99`（避免 `>= 100` 导致系统移除进度环），规避 ANS 10 分钟未更新通知超时导致的任务取消；后台模式下常规刷新不触发冗余 `onStateChange`。
4. **自适应本地回环保活补流（`20s` 心跳 + 半窗 `30s` / `18 KB` 策略）**：
   - `ProxyHubClient` 默认 `heartbeatIntervalMs = 20000`、`heartbeatTimeoutMs = 75000`，采用 `30s` 半窗滚动统计（默认 `windowMs = 30000`, `minBytesPerWindow = 18432`, `chunkBytes = 10240` 即往返 `20,480 B`），即使息屏状态下 JS 定时器被系统拉长 1.5–2 倍，**任意 60 秒系统检测窗口内仍稳定满足 `>= 16,000 B`**；
   - 宿主有真实业务流量时调用 `reportBusinessBytes(bytes)`（或使用 `l3_tun` 通道）即可自动零补流、省略心跳 `'pad'` 字段；同时 `heartbeat_ack` 走前置字符串快路径免去 10 KB `JSON.parse()` 开销，1 秒字节桶聚合控制内存对象上限。

## 宿主应用配置要求

1. 在宿主 HAP 的 `module.json5` 中声明权限与后台模式：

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
    "@proxyhub/keepalive": "file:../path/to/keepalive.har"
  }
}
```

3. 在 UIAbility / 页面中启动（完整 `ProxyHubClient` `l3_tun` / `socks5` 示例见 [`INTEGRATION.md`](./INTEGRATION.md)）：

```ts
import { ProxyKeepAliveManager } from '@proxyhub/keepalive';

const keepAlive = new ProxyKeepAliveManager(this.context, {
  endpoint: 'ws://127.0.0.1:33771',
  notification: {
    title: '代理连接运行中',
    fileName: 'ProxyHub 通道',
    refreshIntervalMs: 120000
  },
  trafficFloor: {
    enabled: true,
    windowMs: 30000,
    minBytesPerWindow: 18432,
    tickIntervalMs: 15000,
    chunkBytes: 10240
  }
});

await keepAlive.start();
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
