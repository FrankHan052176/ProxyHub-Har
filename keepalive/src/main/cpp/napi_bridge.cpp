#include <napi/native_api.h>
#include <hilog/log.h>

#include <cstdint>
#include <string>

#include "virtual_tun_bridge.h"

namespace {

constexpr unsigned int VTUN_LOG_DOMAIN = 0x1236;
constexpr const char* VTUN_LOG_TAG = "ProxyHubVTun";

proxyhub::VirtualTunBridge& getBridge() {
    static proxyhub::VirtualTunBridge instance;
    return instance;
}

void setInt32Property(napi_env env, napi_value obj, const char* name, int32_t value) {
    napi_value val = nullptr;
    napi_create_int32(env, value, &val);
    napi_set_named_property(env, obj, name, val);
}

void setUInt32Property(napi_env env, napi_value obj, const char* name, uint32_t value) {
    napi_value val = nullptr;
    napi_create_uint32(env, value, &val);
    napi_set_named_property(env, obj, name, val);
}

void setDoubleProperty(napi_env env, napi_value obj, const char* name, uint64_t value) {
    napi_value val = nullptr;
    napi_create_double(env, static_cast<double>(value), &val);
    napi_set_named_property(env, obj, name, val);
}

void setBoolProperty(napi_env env, napi_value obj, const char* name, bool value) {
    napi_value val = nullptr;
    napi_get_boolean(env, value, &val);
    napi_set_named_property(env, obj, name, val);
}

napi_value OpenVirtualTun(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    uint32_t mtu = 1500;
    if (argc >= 1 && args[0] != nullptr) {
        napi_valuetype type = napi_undefined;
        napi_typeof(env, args[0], &type);
        if (type == napi_number) {
            uint32_t parsed = 0;
            if (napi_get_value_uint32(env, args[0], &parsed) == napi_ok && parsed >= 576 && parsed <= 65535) {
                mtu = parsed;
            }
        }
    }

    proxyhub::VirtualTunOpenResult openRes = getBridge().open(static_cast<uint16_t>(mtu));
    OH_LOG_Print(
        LOG_APP,
        LOG_INFO,
        VTUN_LOG_DOMAIN,
        VTUN_LOG_TAG,
        "openVirtualTun mtu=%{public}u ok=%{public}d tunFd=%{public}d localUdpPort=%{public}u",
        mtu,
        openRes.ok ? 1 : 0,
        openRes.tunFd,
        static_cast<unsigned int>(openRes.localUdpPort)
    );

    napi_value out = nullptr;
    napi_create_object(env, &out);
    setInt32Property(env, out, "tunFd", openRes.ok ? openRes.tunFd : -1);
    setUInt32Property(env, out, "localUdpPort", openRes.ok ? openRes.localUdpPort : 0);
    return out;
}

napi_value RebindRemote(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    bool ok = false;
    if (argc >= 3 && args[0] != nullptr && args[1] != nullptr && args[2] != nullptr) {
        size_t len = 0;
        napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
        std::string host(len, '\0');
        size_t written = 0;
        if (len > 0) {
            napi_get_value_string_utf8(env, args[0], host.data(), len + 1, &written);
            host.resize(written);
        }

        uint32_t udpPort = 0;
        uint32_t sessionToken = 0;
        if (napi_get_value_uint32(env, args[1], &udpPort) == napi_ok &&
            napi_get_value_uint32(env, args[2], &sessionToken) == napi_ok &&
            udpPort > 0 && udpPort <= 65535 && sessionToken != 0) {
            ok = getBridge().rebindRemote(host, static_cast<uint16_t>(udpPort), sessionToken);
            OH_LOG_Print(
                LOG_APP,
                LOG_INFO,
                VTUN_LOG_DOMAIN,
                VTUN_LOG_TAG,
                "rebindRemote host=%{public}s port=%{public}u token=%{public}u ok=%{public}d",
                host.c_str(),
                udpPort,
                sessionToken,
                ok ? 1 : 0
            );
        }
    }

    napi_value res = nullptr;
    napi_get_boolean(env, ok, &res);
    return res;
}

napi_value GetBridgeStats(napi_env env, napi_callback_info info) {
    (void)info;
    proxyhub::VirtualTunBridgeStats stats = getBridge().getStats();

    napi_value out = nullptr;
    napi_create_object(env, &out);
    setBoolProperty(env, out, "active", stats.active);
    setInt32Property(env, out, "tunFd", stats.tunFd);
    setUInt32Property(env, out, "localUdpPort", stats.localUdpPort);
    setUInt32Property(env, out, "remoteUdpPort", stats.remoteUdpPort);
    setUInt32Property(env, out, "sessionToken", stats.sessionToken);
    setDoubleProperty(env, out, "rxPackets", stats.rxPackets);
    setDoubleProperty(env, out, "txPackets", stats.txPackets);
    setDoubleProperty(env, out, "rxBytes", stats.rxBytes);
    setDoubleProperty(env, out, "txBytes", stats.txBytes);
    return out;
}

napi_value CloseVirtualTun(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    bool closeClientFd = false;
    if (argc >= 1 && args[0] != nullptr) {
        napi_valuetype type = napi_undefined;
        napi_typeof(env, args[0], &type);
        if (type == napi_boolean) {
            napi_get_value_bool(env, args[0], &closeClientFd);
        }
    }

    getBridge().close(closeClientFd);
    OH_LOG_Print(
        LOG_APP,
        LOG_INFO,
        VTUN_LOG_DOMAIN,
        VTUN_LOG_TAG,
        "closeVirtualTun closeClientFd=%{public}d",
        closeClientFd ? 1 : 0
    );

    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"openVirtualTun", nullptr, OpenVirtualTun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"rebindRemote", nullptr, RebindRemote, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getBridgeStats", nullptr, GetBridgeStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"closeVirtualTun", nullptr, CloseVirtualTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module vtunModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "proxyhub_vtun",
    .nm_priv = nullptr,
    .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterProxyHubVTunModule(void) {
    napi_module_register(&vtunModule);
}
