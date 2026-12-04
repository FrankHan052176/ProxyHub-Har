#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace proxyhub {

constexpr int32_t PROXYHUB_ERR_NO_PHYSICAL_NET = -1001;
constexpr int32_t PROXYHUB_ERR_INVALID_PARAM = 401;

struct ProtectSocketResult {
    bool ok = false;
    int32_t netId = 0;
    int32_t errorCode = 0;
};

struct ProtectStats {
    int32_t physicalNetId = 0;
    uint64_t epoch = 0;
    uint64_t okCount = 0;
    uint64_t errCount = 0;
    int32_t lastErrorCode = 0;
};

struct ResolveHostResult {
    bool ok = false;
    int32_t netId = 0;
    int32_t errorCode = 0;
    std::vector<std::string> addresses;
};

namespace protector {

void setPhysicalNet(int32_t netId, uint64_t epoch);
int32_t getPhysicalNetId();
uint64_t getPhysicalNetEpoch();
ProtectSocketResult protectSocket(int32_t socketFd);
ProtectStats getStats();
void resetStats();

/**
 * Resolves `host` via the authoritative physical network `netId`.
 * `family`: 0 = all (AF_UNSPEC), 1 = IPv4 (AF_INET), 2 = IPv6 (AF_INET6).
 */
ResolveHostResult resolveHost(const std::string& host, int32_t family);

#if !defined(__OHOS__)
using TestBindSocketHook = int32_t (*)(int32_t socketFd, int32_t netId);
using TestResolveHostHook = int32_t (*)(
    const char* host,
    int32_t family,
    int32_t netId,
    std::vector<std::string>& outAddresses
);
void setBindSocketHookForTest(TestBindSocketHook hook);
void setResolveHostHookForTest(TestResolveHostHook hook);
#endif

} // namespace protector

} // namespace proxyhub

extern "C" {

/**
 * Binds `socket_fd` directly to ProxyHub's authoritative physical network via OH_NetConn_BindSocket.
 * Fail-closed: returns non-zero (PROXYHUB_ERR_NO_PHYSICAL_NET = -1001) when no physical network is known.
 */
__attribute__((visibility("default"))) int32_t proxyhub_protect_socket(int32_t socket_fd);

/** Returns ProxyHub's current authoritative physical netId (0 when unavailable). */
__attribute__((visibility("default"))) int32_t proxyhub_get_physical_net_id(void);

/** Returns ProxyHub's monotonically increasing physical network change epoch. */
__attribute__((visibility("default"))) uint64_t proxyhub_get_physical_net_epoch(void);

/** Updates the cached authoritative physical network ID and epoch. */
__attribute__((visibility("default"))) void proxyhub_set_physical_net(int32_t net_id, uint64_t epoch);

}
