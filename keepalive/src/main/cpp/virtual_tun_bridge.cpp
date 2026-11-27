#include "virtual_tun_bridge.h"

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>

namespace proxyhub {

namespace {

constexpr size_t MAX_PACKET_SIZE = 65536;
constexpr int SOCKET_BUF_BYTES = 512 * 1024;
constexpr int FALLBACK_BUF_BYTES = 256 * 1024;
constexpr int64_t HELLO_KEEPALIVE_MS = 30000;

inline void writeU32BE(uint8_t* p, uint32_t v) {
    p[0] = static_cast<uint8_t>((v >> 24) & 0xFF);
    p[1] = static_cast<uint8_t>((v >> 16) & 0xFF);
    p[2] = static_cast<uint8_t>((v >> 8) & 0xFF);
    p[3] = static_cast<uint8_t>(v & 0xFF);
}

inline uint32_t readU32BE(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) |
           static_cast<uint32_t>(p[3]);
}

void closeFd(int& fd) {
    if (fd >= 0) {
        ::close(fd);
        fd = -1;
    }
}

} // namespace

VirtualTunBridge::VirtualTunBridge() = default;

VirtualTunBridge::~VirtualTunBridge() {
    close(true);
}

int64_t VirtualTunBridge::nowMs() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

bool VirtualTunBridge::setNonBlocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
        return false;
    }
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

void VirtualTunBridge::setCloexec(int fd) {
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

void VirtualTunBridge::configureSocketBuffers(int fd) {
    int rcv = SOCKET_BUF_BYTES;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv)) != 0) {
        int fallback = FALLBACK_BUF_BYTES;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &fallback, sizeof(fallback));
    }
    int snd = SOCKET_BUF_BYTES;
    if (setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &snd, sizeof(snd)) != 0) {
        int fallback = FALLBACK_BUF_BYTES;
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &fallback, sizeof(fallback));
    }
#ifdef SO_NOSIGPIPE
    int noSigPipe = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
#endif
}

VirtualTunOpenResult VirtualTunBridge::open(uint16_t mtu) {
    close(true);

    std::lock_guard<std::mutex> lock(lifecycleMutex_);
    mtu_ = mtu >= 576 ? mtu : 1500;

    int sv[2] = {-1, -1};
    int sockType = SOCK_DGRAM;
#ifdef SOCK_CLOEXEC
    sockType |= SOCK_CLOEXEC;
#endif
    if (socketpair(AF_UNIX, sockType, 0, sv) != 0) {
        return VirtualTunOpenResult{};
    }
    setCloexec(sv[0]);
    setCloexec(sv[1]);

    if (!setNonBlocking(sv[1])) {
        ::close(sv[0]);
        ::close(sv[1]);
        return VirtualTunOpenResult{};
    }
    configureSocketBuffers(sv[0]);
    configureSocketBuffers(sv[1]);

    int udpType = SOCK_DGRAM;
#ifdef SOCK_CLOEXEC
    udpType |= SOCK_CLOEXEC;
#endif
    int udpFd = socket(AF_INET, udpType, 0);
    if (udpFd < 0) {
        ::close(sv[0]);
        ::close(sv[1]);
        return VirtualTunOpenResult{};
    }
    setCloexec(udpFd);
    if (!setNonBlocking(udpFd)) {
        ::close(udpFd);
        ::close(sv[0]);
        ::close(sv[1]);
        return VirtualTunOpenResult{};
    }
    configureSocketBuffers(udpFd);

    sockaddr_in localAddr{};
    localAddr.sin_family = AF_INET;
    localAddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    localAddr.sin_port = htons(0);
    if (bind(udpFd, reinterpret_cast<const sockaddr*>(&localAddr), sizeof(localAddr)) != 0) {
        ::close(udpFd);
        ::close(sv[0]);
        ::close(sv[1]);
        return VirtualTunOpenResult{};
    }

    socklen_t addrLen = sizeof(localAddr);
    if (getsockname(udpFd, reinterpret_cast<sockaddr*>(&localAddr), &addrLen) != 0) {
        ::close(udpFd);
        ::close(sv[0]);
        ::close(sv[1]);
        return VirtualTunOpenResult{};
    }

    int wakeFds[2] = {-1, -1};
    if (pipe(wakeFds) != 0) {
        ::close(udpFd);
        ::close(sv[0]);
        ::close(sv[1]);
        return VirtualTunOpenResult{};
    }
    setCloexec(wakeFds[0]);
    setCloexec(wakeFds[1]);
    setNonBlocking(wakeFds[0]);
    setNonBlocking(wakeFds[1]);

    {
        std::lock_guard<std::mutex> rlock(remoteMutex_);
        std::memset(&remoteAddr_, 0, sizeof(remoteAddr_));
        remoteUdpPort_ = 0;
        sessionToken_ = 0;
    }

    rxPackets_.store(0, std::memory_order_relaxed);
    txPackets_.store(0, std::memory_order_relaxed);
    rxBytes_.store(0, std::memory_order_relaxed);
    txBytes_.store(0, std::memory_order_relaxed);

    tunFd_ = sv[0];
    bridgeFd_ = sv[1];
    udpFd_ = udpFd;
    wakeupPipe_[0] = wakeFds[0];
    wakeupPipe_[1] = wakeFds[1];
    localUdpPort_ = ntohs(localAddr.sin_port);
    running_.store(true, std::memory_order_release);

    workerThread_ = std::thread(&VirtualTunBridge::workerLoop, this);

    VirtualTunOpenResult res;
    res.ok = true;
    res.tunFd = tunFd_;
    res.localUdpPort = localUdpPort_;
    return res;
}

bool VirtualTunBridge::rebindRemote(const std::string& host, uint16_t udpPort, uint32_t sessionToken) {
    if (!running_.load(std::memory_order_acquire) || udpPort == 0 || sessionToken == 0) {
        return false;
    }

    const std::string targetHost = host.empty() ? std::string("127.0.0.1") : host;
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(udpPort);
    if (inet_pton(AF_INET, targetHost.c_str(), &addr.sin_addr) != 1) {
        return false;
    }

    {
        std::lock_guard<std::mutex> rlock(remoteMutex_);
        remoteAddr_ = addr;
        remoteUdpPort_ = udpPort;
        sessionToken_ = sessionToken;
    }
    pokeWakeup();
    return true;
}

VirtualTunBridgeStats VirtualTunBridge::getStats() const {
    VirtualTunBridgeStats stats;
    stats.active = running_.load(std::memory_order_acquire);
    stats.tunFd = tunFd_;
    stats.localUdpPort = localUdpPort_;
    {
        std::lock_guard<std::mutex> rlock(remoteMutex_);
        stats.remoteUdpPort = remoteUdpPort_;
        stats.sessionToken = sessionToken_;
    }
    stats.rxPackets = rxPackets_.load(std::memory_order_relaxed);
    stats.txPackets = txPackets_.load(std::memory_order_relaxed);
    stats.rxBytes = rxBytes_.load(std::memory_order_relaxed);
    stats.txBytes = txBytes_.load(std::memory_order_relaxed);
    return stats;
}

void VirtualTunBridge::close(bool closeClientFd) {
    std::lock_guard<std::mutex> lock(lifecycleMutex_);
    running_.store(false, std::memory_order_release);
    pokeWakeup();

    if (workerThread_.joinable()) {
        workerThread_.join();
    }

    closeFd(bridgeFd_);
    closeFd(udpFd_);
    closeFd(wakeupPipe_[0]);
    closeFd(wakeupPipe_[1]);
    if (closeClientFd) {
        closeFd(tunFd_);
    } else {
        tunFd_ = -1;
    }
    localUdpPort_ = 0;

    {
        std::lock_guard<std::mutex> rlock(remoteMutex_);
        std::memset(&remoteAddr_, 0, sizeof(remoteAddr_));
        remoteUdpPort_ = 0;
        sessionToken_ = 0;
    }
}

void VirtualTunBridge::pokeWakeup() {
    int fd = wakeupPipe_[1];
    if (fd >= 0) {
        uint8_t byte = 1;
        ssize_t ignored = ::write(fd, &byte, 1);
        (void)ignored;
    }
}

void VirtualTunBridge::sendHello(const sockaddr_in& remoteAddr, uint32_t token) {
    if (udpFd_ < 0 || token == 0) {
        return;
    }
    uint8_t hello[4];
    writeU32BE(hello, token);
    ssize_t ignored = sendto(
        udpFd_,
        hello,
        sizeof(hello),
        0,
        reinterpret_cast<const sockaddr*>(&remoteAddr),
        sizeof(remoteAddr)
    );
    (void)ignored;
}

void VirtualTunBridge::workerLoop() {
    std::vector<uint8_t> pktBuf(4 + MAX_PACKET_SIZE);
    int64_t lastHelloMs = 0;
    bool bridgePeerClosed = false;

    while (running_.load(std::memory_order_acquire)) {
        pollfd fds[3];
        fds[0].fd = bridgePeerClosed ? -1 : bridgeFd_;
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        fds[1].fd = udpFd_;
        fds[1].events = POLLIN;
        fds[1].revents = 0;
        fds[2].fd = wakeupPipe_[0];
        fds[2].events = POLLIN;
        fds[2].revents = 0;

        uint16_t prePort = 0;
        uint32_t preToken = 0;
        {
            std::lock_guard<std::mutex> rlock(remoteMutex_);
            prePort = remoteUdpPort_;
            preToken = sessionToken_;
        }

        int timeoutMs = -1;
        if (prePort > 0 && preToken != 0) {
            const int64_t remaining = (lastHelloMs == 0)
                ? 0
                : std::max<int64_t>(0, HELLO_KEEPALIVE_MS - (nowMs() - lastHelloMs));
            timeoutMs = static_cast<int>(std::min<int64_t>(remaining, HELLO_KEEPALIVE_MS));
        }

        int rc = poll(fds, 3, timeoutMs);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (!running_.load(std::memory_order_acquire)) {
            break;
        }

        bool woken = false;
        if ((fds[2].revents & POLLIN) != 0) {
            woken = true;
            uint8_t drain[64];
            while (::read(wakeupPipe_[0], drain, sizeof(drain)) > 0) {
            }
            if (!running_.load(std::memory_order_acquire)) {
                break;
            }
        }

        sockaddr_in remoteAddr{};
        uint16_t remotePort = 0;
        uint32_t token = 0;
        {
            std::lock_guard<std::mutex> rlock(remoteMutex_);
            remoteAddr = remoteAddr_;
            remotePort = remoteUdpPort_;
            token = sessionToken_;
        }

        const int64_t now = nowMs();
        if (remotePort > 0 && token != 0 &&
            (woken || lastHelloMs == 0 || (now - lastHelloMs) >= HELLO_KEEPALIVE_MS)) {
            sendHello(remoteAddr, token);
            lastHelloMs = now;
        }

        if ((fds[0].revents & POLLIN) != 0) {
            for (;;) {
                ssize_t n = recv(bridgeFd_, pktBuf.data() + 4, MAX_PACKET_SIZE, 0);
                if (n < 0) {
                    if (errno == EINTR) {
                        continue;
                    }
                    if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break;
                    }
                    bridgePeerClosed = true;
                    break;
                }
                if (n == 0) {
                    continue;
                }
                if (remotePort > 0 && token != 0) {
                    writeU32BE(pktBuf.data(), token);
                    ssize_t sent = sendto(
                        udpFd_,
                        pktBuf.data(),
                        static_cast<size_t>(n) + 4,
                        0,
                        reinterpret_cast<const sockaddr*>(&remoteAddr),
                        sizeof(remoteAddr)
                    );
                    if (sent > 4) {
                        txPackets_.fetch_add(1, std::memory_order_relaxed);
                        txBytes_.fetch_add(static_cast<uint64_t>(n), std::memory_order_relaxed);
                    }
                }
            }
        } else if ((fds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) != 0) {
            bridgePeerClosed = true;
        }

        if ((fds[1].revents & POLLIN) != 0) {
            for (;;) {
                sockaddr_in srcAddr{};
                socklen_t srcLen = sizeof(srcAddr);
                ssize_t n = recvfrom(
                    udpFd_,
                    pktBuf.data(),
                    pktBuf.size(),
                    0,
                    reinterpret_cast<sockaddr*>(&srcAddr),
                    &srcLen
                );
                if (n < 0) {
                    if (errno == EINTR) {
                        continue;
                    }
                    if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break;
                    }
                    break;
                }
                if (n <= 4) {
                    continue;
                }
                const uint32_t pktToken = readU32BE(pktBuf.data());
                if (token == 0 || pktToken != token) {
                    continue;
                }
                if (!bridgePeerClosed && bridgeFd_ >= 0) {
                    int sendFlags = MSG_DONTWAIT;
#ifdef MSG_NOSIGNAL
                    sendFlags |= MSG_NOSIGNAL;
#endif
                    ssize_t sent = send(
                        bridgeFd_,
                        pktBuf.data() + 4,
                        static_cast<size_t>(n - 4),
                        sendFlags
                    );
                    if (sent > 0) {
                        rxPackets_.fetch_add(1, std::memory_order_relaxed);
                        rxBytes_.fetch_add(static_cast<uint64_t>(sent), std::memory_order_relaxed);
                    }
                }
            }
        }
    }
}

} // namespace proxyhub
