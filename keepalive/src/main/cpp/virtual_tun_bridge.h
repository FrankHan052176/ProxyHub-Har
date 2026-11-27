#pragma once

#include <atomic>
#include <cstdint>
#include <mutex>
#include <netinet/in.h>
#include <string>
#include <thread>

namespace proxyhub {

struct VirtualTunOpenResult {
    bool ok = false;
    int tunFd = -1;
    uint16_t localUdpPort = 0;
};

struct VirtualTunBridgeStats {
    bool active = false;
    int tunFd = -1;
    uint16_t localUdpPort = 0;
    uint16_t remoteUdpPort = 0;
    uint32_t sessionToken = 0;
    uint64_t rxPackets = 0;
    uint64_t txPackets = 0;
    uint64_t rxBytes = 0;
    uint64_t txBytes = 0;
};

class VirtualTunBridge {
public:
    VirtualTunBridge();
    ~VirtualTunBridge();

    VirtualTunBridge(const VirtualTunBridge&) = delete;
    VirtualTunBridge& operator=(const VirtualTunBridge&) = delete;

    VirtualTunOpenResult open(uint16_t mtu);
    bool rebindRemote(const std::string& host, uint16_t udpPort, uint32_t sessionToken);
    VirtualTunBridgeStats getStats() const;
    void close(bool closeClientFd = false);

private:
    void workerLoop();
    void sendHello(const sockaddr_in& remoteAddr, uint32_t token);
    void pokeWakeup();
    static bool setNonBlocking(int fd);
    static void setCloexec(int fd);
    static void configureSocketBuffers(int fd);
    static int64_t nowMs();

    mutable std::mutex lifecycleMutex_;
    mutable std::mutex remoteMutex_;

    std::atomic<bool> running_{false};
    int tunFd_{-1};
    int bridgeFd_{-1};
    int udpFd_{-1};
    int wakeupPipe_[2]{-1, -1};
    uint16_t mtu_{1500};
    uint16_t localUdpPort_{0};

    sockaddr_in remoteAddr_{};
    uint16_t remoteUdpPort_{0};
    uint32_t sessionToken_{0};

    std::atomic<uint64_t> rxPackets_{0};
    std::atomic<uint64_t> txPackets_{0};
    std::atomic<uint64_t> rxBytes_{0};
    std::atomic<uint64_t> txBytes_{0};

    std::thread workerThread_;
};

} // namespace proxyhub
