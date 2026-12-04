# @proxyhub/keepalive (ProxyHub Third-Party Client SDK)

面向接入 **ProxyHub** 的 HarmonyOS 三方应用（手机 / 平板 / 2in1 通用）的客户端接入库与 Native L3 虚拟 TUN 桥接共享包（HAR，v2.0.0）。

> 面向 AI / LLM 编码助手的精简 API 与协议参考请查看 [`agent.md`](./agent.md)。

## 核心能力

基于 HarmonyOS API 26+，提供开箱即用的四步式接入接口：

1. **安装检测与一键拉起（`checkProxyHub` / `openProxyHub`）**：
   - 通过 HarmonyOS `DataShare`（`SHARED_CONFIG`, `allowList: ['all']`）零权限检测 ProxyHub **是否已安装**与**是否正在运行**，并自动发现动态监听端口；
   - 已安装但未启动时，调用 `openProxyHub(context)` 通过 Deep Link（`proxyhub://open`）主动拉起 ProxyHub，可选自动请求启动隧道并等待端口就绪。
2. **一键注册与 L3 虚拟 TUN 直通（`registerProxyHubL3Tun`）**：
   - 内置 `arm64-v8a/libproxyhub_vtun.so`（C++17 `VirtualTunBridge` + Socket 保护器），注册完成直接通过 `session.tunFd` 获得标准 POSIX `int tunFd`，喂给 EasyTier、WireGuard、OpenVPN、ZeroTier、Sing-box TUN 等任意 L3 引擎；注册失败自动回收 fd；
   - 默认采用 `'self_protect'` 零 VPN 重启模式：ProxyHub 通过本地控制链路实时推送权威物理网络（Wi-Fi ↔ 蜂窝切换、校验状态、物理 DNS），宿主无需 `GET_NETWORK_INFO` 权限即可通过 `session.protectSocket(fd)` / `protectProxyHubSocket(fd)`（或原生 C 符号 `proxyhub_protect_socket(fd)`）直接将外层 socket 绑定至物理网卡（无物理网时 fail-closed 防回环），并通过 `onNetworkChange` 第一时间感知切网重连；
   - 支持运行期增量热更新 `session.updatePolicy(patch)`、动态 `upsertDnsRules` / `removeDnsRules`、`resolveHostOnPhysicalNet()` 物理网 DNS 解析以及 `inboundLocalProxy` 入站本地 TCP 转发。
3. **一键反注册（`unregisterProxyHub`）**：
   - 撤回路由与 DNS 规则、关闭本地桥接线程并释放会话资源；支持通过 `closeTunFd` 控制是否由 SDK 关闭 `tunFd`。
4. **按需开启的可选后台长时任务（`keepAlive`，默认关闭）**：
   - 默认不申请任何后台权限、不弹出后台通知；仅在业务需要长时间后台驻留时传入 `keepAlive: true` 或 `{ title, subtitle }` 按需开启。

## 快速开始（约 15 行代码）

### 1. 引入依赖

在模块 `oh-package.json5` 中引入 `keepalive.har`：

```json5
{
  "dependencies": {
    "@proxyhub/keepalive": "file:./libs/keepalive.har"
  }
}
```

### 2. 检测、拉起、注册并获取 L3 TUN

默认模式下，宿主应用**无需额外配置任何权限或 `backgroundModes`**（HAR 已声明 `ohos.permission.INTERNET`）。

```ts
import common from '@ohos.app.ability.common';
import {
  checkProxyHub,
  openProxyHub,
  registerProxyHubL3Tun,
  unregisterProxyHub,
  ProxyHubSession
} from '@proxyhub/keepalive';

async function connectWithProxyHub(context: common.UIAbilityContext): Promise<ProxyHubSession | undefined> {
  // 1) 检测 ProxyHub 安装与运行状态（零权限、不抛异常）
  const status = await checkProxyHub();
  if (!status.installed) {
    // 引导用户安装 ProxyHub
    return undefined;
  }
  if (!status.running) {
    // 2) 主动拉起 ProxyHub（可选 autoStartVpn / waitReadyTimeoutMs）
    const ready = await openProxyHub(context, { autoStartVpn: true, waitReadyTimeoutMs: 5000 });
    if (!ready.running) {
      return undefined;
    }
  }

  // 3) 一键注册并拿到标准 POSIX tunFd（默认 self_protect + keepAlive 关闭）
  const session: ProxyHubSession = await registerProxyHubL3Tun(context, {
    displayName: 'MyL3App',
    tunIp: '10.144.144.2',
    routes: [{ cidr: '10.144.144.0/24', action: 'proxy', comment: '虚拟组网网段' }],
    onNetworkChange: (net, prev) => {
      // ProxyHub 实时推送物理切网事件（如 Wi-Fi <-> 5G），可立即触发原生引擎重连
      console.info(`Physical net: netId=${net.netId} bearer=${net.bearer} validated=${net.validated}`);
    }
  });

  const tunFd: number = session.tunFd; // 直接交给原生 C/Rust/Go 引擎
  // 外层 socket 保护：ArkTS 调 session.protectSocket(fd)，原生线程可直接调 proxyhub_protect_socket(fd)
  // myNativeCore.startWithTunFd(tunFd);
  return session;
}

// 4) 退出时一键反注册
async function disconnect(session: ProxyHubSession): Promise<void> {
  // myNativeCore.stop();
  await unregisterProxyHub(session);
}
```

> 若宿主需要同时启用 SDK 内置的后台运行支持，只需传 `keepAlive: true`（或 `{ title, subtitle }`），并在宿主 `module.json5` 声明 `ohos.permission.KEEP_BACKGROUND_RUNNING` 与 `backgroundModes: ["dataTransfer"]`，详见 [`agent.md`](./agent.md)。

## 获取或构建 HAR

### 方式一：直接下载预编译产物（推荐）

前往 [GitHub Releases](https://github.com/FrankHan052176/ProxyHub-Har/releases) 下载对应版本的 `keepalive.har`（已内置 `arm64-v8a/libproxyhub_vtun.so`），放到宿主工程的 `entry/libs/keepalive.har` 并执行 `ohpm install`。

### 方式二：从源码自行构建

要求安装 HarmonyOS Command Line Tools（API 26+，设置 `HARMONY_CLT` 指向工具链根目录）：

```bash
export HARMONY_CLT=/path/to/command-line-tools
export DEVECO_SDK_HOME="$HARMONY_CLT/sdk"
export PATH="$HARMONY_CLT/bin:$HARMONY_CLT/tool/node/bin:$PATH"

ohpm install --all
hvigorw assembleHar --mode module -p module=keepalive@default -p product=default -p buildMode=release --no-daemon
```

产物位于：`keepalive/build/default/outputs/default/keepalive.har`。

## 许可证

本项目采用 [Apache License 2.0](./LICENSE) 开源许可。
