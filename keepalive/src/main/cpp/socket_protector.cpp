#include "socket_protector.h"

#include <arpa/inet.h>
#include <atomic>
#include <cstring>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/socket.h>

#if defined(__OHOS__)
#include <network/netmanager/net_connection.h>
#endif

namespace proxyhub {
namespace protector {

namespace {

std::atomic<int32_t> g_physicalNetId{0};
std::atomic<uint64_t> g_physicalNetEpoch{0};
std::atomic<uint64_t> g_protectOkCount{0};
std::atomic<uint64_t> g_protectErrCount{0};
std::atomic<int32_t> g_lastErrorCode{0};

#if !defined(__OHOS__)
std::atomic<TestBindSocketHook> g_testBindHook{nullptr};
std::atomic<TestResolveHostHook> g_testResolveHook{nullptr};
#endif

} // namespace

void setPhysicalNet(int32_t netId, uint64_t epoch) {
    const int32_t normalized = netId > 0 ? netId : 0;
    g_physicalNetId.store(normalized, std::memory_order_release);
    g_physicalNetEpoch.store(epoch, std::memory_order_release);
}

int32_t getPhysicalNetId() {
    return g_physicalNetId.load(std::memory_order_acquire);
}

uint64_t getPhysicalNetEpoch() {
    return g_physicalNetEpoch.load(std::memory_order_acquire);
}

ProtectSocketResult protectSocket(int32_t socketFd) {
    ProtectSocketResult result;
    const int32_t netId = g_physicalNetId.load(std::memory_order_acquire);
    result.netId = netId;

    if (socketFd < 0) {
        result.ok = false;
        result.errorCode = PROXYHUB_ERR_INVALID_PARAM;
        g_protectErrCount.fetch_add(1, std::memory_order_relaxed);
        g_lastErrorCode.store(result.errorCode, std::memory_order_relaxed);
        return result;
    }

    // Fail-closed: never silently accept an unbound socket during no-network transitions,
    // which would otherwise leak underlay traffic back into ProxyHub's VPN TUN.
    if (netId <= 0) {
        result.ok = false;
        result.errorCode = PROXYHUB_ERR_NO_PHYSICAL_NET;
        g_protectErrCount.fetch_add(1, std::memory_order_relaxed);
        g_lastErrorCode.store(result.errorCode, std::memory_order_relaxed);
        return result;
    }

    int32_t rc = -1;
#if defined(__OHOS__)
    NetConn_NetHandle handle{};
    handle.netId = netId;
    rc = OH_NetConn_BindSocket(socketFd, &handle);
#else
    TestBindSocketHook hook = g_testBindHook.load(std::memory_order_acquire);
    if (hook != nullptr) {
        rc = hook(socketFd, netId);
    } else {
        rc = 0;
    }
#endif

    if (rc == 0) {
        result.ok = true;
        result.errorCode = 0;
        g_protectOkCount.fetch_add(1, std::memory_order_relaxed);
        g_lastErrorCode.store(0, std::memory_order_relaxed);
    } else {
        result.ok = false;
        result.errorCode = rc;
        g_protectErrCount.fetch_add(1, std::memory_order_relaxed);
        g_lastErrorCode.store(rc, std::memory_order_relaxed);
    }
    return result;
}

ProtectStats getStats() {
    ProtectStats s;
    s.physicalNetId = g_physicalNetId.load(std::memory_order_acquire);
    s.epoch = g_physicalNetEpoch.load(std::memory_order_acquire);
    s.okCount = g_protectOkCount.load(std::memory_order_relaxed);
    s.errCount = g_protectErrCount.load(std::memory_order_relaxed);
    s.lastErrorCode = g_lastErrorCode.load(std::memory_order_relaxed);
    return s;
}

void resetStats() {
    g_protectOkCount.store(0, std::memory_order_relaxed);
    g_protectErrCount.store(0, std::memory_order_relaxed);
    g_lastErrorCode.store(0, std::memory_order_relaxed);
}

ResolveHostResult resolveHost(const std::string& host, int32_t family) {
    ResolveHostResult out;
    const int32_t netId = g_physicalNetId.load(std::memory_order_acquire);
    out.netId = netId;

    if (host.empty() || host.size() > 253) {
        out.ok = false;
        out.errorCode = PROXYHUB_ERR_INVALID_PARAM;
        return out;
    }
    if (netId <= 0) {
        out.ok = false;
        out.errorCode = PROXYHUB_ERR_NO_PHYSICAL_NET;
        return out;
    }

#if defined(__OHOS__)
    struct addrinfo hints{};
    hints.ai_socktype = SOCK_STREAM;
    if (family == 1) {
        hints.ai_family = AF_INET;
    } else if (family == 2) {
        hints.ai_family = AF_INET6;
    } else {
        hints.ai_family = AF_UNSPEC;
    }

    std::vector<char> hostBuf(host.begin(), host.end());
    hostBuf.push_back('\0');

    struct addrinfo* res = nullptr;
    int32_t rc = OH_NetConn_GetAddrInfo(hostBuf.data(), nullptr, &hints, &res, netId);
    if (rc != 0) {
        out.ok = false;
        out.errorCode = rc;
        if (res != nullptr) {
            OH_NetConn_FreeDnsResult(res);
        }
        return out;
    }

    for (struct addrinfo* p = res; p != nullptr; p = p->ai_next) {
        char ipBuf[INET6_ADDRSTRLEN] = {0};
        const char* str = nullptr;
        if (p->ai_family == AF_INET && p->ai_addr != nullptr) {
            const auto* sin = reinterpret_cast<const sockaddr_in*>(p->ai_addr);
            str = inet_ntop(AF_INET, &sin->sin_addr, ipBuf, sizeof(ipBuf));
        } else if (p->ai_family == AF_INET6 && p->ai_addr != nullptr) {
            const auto* sin6 = reinterpret_cast<const sockaddr_in6*>(p->ai_addr);
            str = inet_ntop(AF_INET6, &sin6->sin6_addr, ipBuf, sizeof(ipBuf));
        }
        if (str != nullptr && str[0] != '\0') {
            std::string addr(str);
            bool dup = false;
            for (const auto& existing : out.addresses) {
                if (existing == addr) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                out.addresses.push_back(std::move(addr));
            }
        }
    }
    if (res != nullptr) {
        OH_NetConn_FreeDnsResult(res);
    }
    out.ok = !out.addresses.empty();
    out.errorCode = out.ok ? 0 : -1;
    return out;
#else
    TestResolveHostHook hook = g_testResolveHook.load(std::memory_order_acquire);
    if (hook != nullptr) {
        int32_t rc = hook(host.c_str(), family, netId, out.addresses);
        out.ok = (rc == 0 && !out.addresses.empty());
        out.errorCode = rc;
        return out;
    }
    out.ok = false;
    out.errorCode = -1;
    return out;
#endif
}

#if !defined(__OHOS__)
void setBindSocketHookForTest(TestBindSocketHook hook) {
    g_testBindHook.store(hook, std::memory_order_release);
}

void setResolveHostHookForTest(TestResolveHostHook hook) {
    g_testResolveHook.store(hook, std::memory_order_release);
}
#endif

} // namespace protector
} // namespace proxyhub

extern "C" {

int32_t proxyhub_protect_socket(int32_t socket_fd) {
    proxyhub::ProtectSocketResult res = proxyhub::protector::protectSocket(socket_fd);
    return res.ok ? 0 : (res.errorCode != 0 ? res.errorCode : -1);
}

int32_t proxyhub_get_physical_net_id(void) {
    return proxyhub::protector::getPhysicalNetId();
}

uint64_t proxyhub_get_physical_net_epoch(void) {
    return proxyhub::protector::getPhysicalNetEpoch();
}

void proxyhub_set_physical_net(int32_t net_id, uint64_t epoch) {
    proxyhub::protector::setPhysicalNet(net_id, epoch);
}

}
