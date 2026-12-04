#include <napi/native_api.h>
#include <hilog/log.h>

#include <cstdint>
#include <string>
#include <vector>

#include "socket_protector.h"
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

napi_value SetPhysicalNet(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    int32_t netId = 0;
    uint64_t epoch = 0;
    if (argc >= 1 && args[0] != nullptr) {
        napi_valuetype type = napi_undefined;
        napi_typeof(env, args[0], &type);
        if (type == napi_number) {
            napi_get_value_int32(env, args[0], &netId);
        }
    }
    if (argc >= 2 && args[1] != nullptr) {
        napi_valuetype type = napi_undefined;
        napi_typeof(env, args[1], &type);
        if (type == napi_number) {
            double rawEpoch = 0.0;
            if (napi_get_value_double(env, args[1], &rawEpoch) == napi_ok && rawEpoch > 0.0) {
                epoch = static_cast<uint64_t>(rawEpoch);
            }
        }
    }

    proxyhub::protector::setPhysicalNet(netId, epoch);
    OH_LOG_Print(
        LOG_APP,
        LOG_INFO,
        VTUN_LOG_DOMAIN,
        VTUN_LOG_TAG,
        "setPhysicalNet netId=%{public}d epoch=%{public}llu",
        netId,
        static_cast<unsigned long long>(epoch)
    );

    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value ProtectSocket(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    int32_t socketFd = -1;
    if (argc >= 1 && args[0] != nullptr) {
        napi_valuetype type = napi_undefined;
        napi_typeof(env, args[0], &type);
        if (type == napi_number) {
            napi_get_value_int32(env, args[0], &socketFd);
        }
    }

    proxyhub::ProtectSocketResult res = proxyhub::protector::protectSocket(socketFd);
    napi_value out = nullptr;
    napi_create_object(env, &out);
    setBoolProperty(env, out, "ok", res.ok);
    setInt32Property(env, out, "netId", res.netId);
    setInt32Property(env, out, "errorCode", res.errorCode);
    return out;
}

napi_value GetProtectStats(napi_env env, napi_callback_info info) {
    (void)info;
    proxyhub::ProtectStats stats = proxyhub::protector::getStats();

    napi_value out = nullptr;
    napi_create_object(env, &out);
    setInt32Property(env, out, "physicalNetId", stats.physicalNetId);
    setDoubleProperty(env, out, "epoch", stats.epoch);
    setDoubleProperty(env, out, "okCount", stats.okCount);
    setDoubleProperty(env, out, "errCount", stats.errCount);
    setInt32Property(env, out, "lastErrorCode", stats.lastErrorCode);
    return out;
}

struct ResolveHostWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string host;
    int32_t family = 0;
    proxyhub::ResolveHostResult result;
};

void ResolveHostExecute(napi_env env, void* data) {
    (void)env;
    auto* ctx = static_cast<ResolveHostWork*>(data);
    ctx->result = proxyhub::protector::resolveHost(ctx->host, ctx->family);
}

void ResolveHostComplete(napi_env env, napi_status status, void* data) {
    auto* ctx = static_cast<ResolveHostWork*>(data);
    napi_value out = nullptr;
    napi_create_object(env, &out);
    if (status == napi_ok) {
        setBoolProperty(env, out, "ok", ctx->result.ok);
        setInt32Property(env, out, "netId", ctx->result.netId);
        setInt32Property(env, out, "errorCode", ctx->result.errorCode);
        napi_value arr = nullptr;
        napi_create_array_with_length(env, ctx->result.addresses.size(), &arr);
        for (size_t i = 0; i < ctx->result.addresses.size(); ++i) {
            napi_value strVal = nullptr;
            napi_create_string_utf8(
                env,
                ctx->result.addresses[i].c_str(),
                ctx->result.addresses[i].size(),
                &strVal
            );
            napi_set_element(env, arr, static_cast<uint32_t>(i), strVal);
        }
        napi_set_named_property(env, out, "addresses", arr);
    } else {
        setBoolProperty(env, out, "ok", false);
        setInt32Property(env, out, "netId", proxyhub::protector::getPhysicalNetId());
        setInt32Property(env, out, "errorCode", -1);
        napi_value arr = nullptr;
        napi_create_array_with_length(env, 0, &arr);
        napi_set_named_property(env, out, "addresses", arr);
    }
    napi_resolve_deferred(env, ctx->deferred, out);
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

napi_value ResolveHostOnPhysicalNet(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    std::string host;
    int32_t family = 0;
    if (argc >= 1 && args[0] != nullptr) {
        napi_valuetype type = napi_undefined;
        napi_typeof(env, args[0], &type);
        if (type == napi_string) {
            size_t len = 0;
            napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
            if (len > 0 && len <= 253) {
                host.resize(len, '\0');
                size_t written = 0;
                napi_get_value_string_utf8(env, args[0], host.data(), len + 1, &written);
                host.resize(written);
            }
        }
    }
    if (argc >= 2 && args[1] != nullptr) {
        napi_valuetype type = napi_undefined;
        napi_typeof(env, args[1], &type);
        if (type == napi_number) {
            napi_get_value_int32(env, args[1], &family);
        }
    }

    napi_value promise = nullptr;
    napi_deferred deferred = nullptr;
    if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
        napi_value undef = nullptr;
        napi_get_undefined(env, &undef);
        return undef;
    }

    auto* ctx = new ResolveHostWork();
    ctx->deferred = deferred;
    ctx->host = std::move(host);
    ctx->family = family;

    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "proxyhub_resolve_host", NAPI_AUTO_LENGTH, &resourceName);
    if (napi_create_async_work(
            env,
            nullptr,
            resourceName,
            ResolveHostExecute,
            ResolveHostComplete,
            ctx,
            &ctx->work
        ) != napi_ok) {
        delete ctx;
        napi_value out = nullptr;
        napi_create_object(env, &out);
        setBoolProperty(env, out, "ok", false);
        setInt32Property(env, out, "netId", proxyhub::protector::getPhysicalNetId());
        setInt32Property(env, out, "errorCode", -1);
        napi_value arr = nullptr;
        napi_create_array_with_length(env, 0, &arr);
        napi_set_named_property(env, out, "addresses", arr);
        napi_resolve_deferred(env, deferred, out);
        return promise;
    }
    if (napi_queue_async_work(env, ctx->work) != napi_ok) {
        napi_delete_async_work(env, ctx->work);
        delete ctx;
        napi_value out = nullptr;
        napi_create_object(env, &out);
        setBoolProperty(env, out, "ok", false);
        setInt32Property(env, out, "netId", proxyhub::protector::getPhysicalNetId());
        setInt32Property(env, out, "errorCode", -1);
        napi_value arr = nullptr;
        napi_create_array_with_length(env, 0, &arr);
        napi_set_named_property(env, out, "addresses", arr);
        napi_resolve_deferred(env, deferred, out);
        return promise;
    }
    return promise;
}

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"openVirtualTun", nullptr, OpenVirtualTun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"rebindRemote", nullptr, RebindRemote, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getBridgeStats", nullptr, GetBridgeStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"closeVirtualTun", nullptr, CloseVirtualTun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setPhysicalNet", nullptr, SetPhysicalNet, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"protectSocket", nullptr, ProtectSocket, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getProtectStats", nullptr, GetProtectStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"resolveHostOnPhysicalNet", nullptr, ResolveHostOnPhysicalNet, nullptr, nullptr, nullptr, napi_default, nullptr},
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
