/**
 * 建木投屏手机端音频采集服务（native 核心）
 *
 * 链路：OH_AVScreenCapture（内录音源）采集系统音频 PCM
 *      -> 本机 9960 端口 TCP 推流
 *      -> hdc rport 反向转发到电脑（AudioSyncService.java 播放）
 *
 * 线上协议（与 AudioSyncService.java 常量区完全一致，勿单侧改动）：
 *   - 连接建立后先发 16 字节元数据（全部小端 u32）：
 *       [0:4]  魔数 MAGIC_NUMBER
 *       [4:8]  采样率 sampleRate
 *       [8:12] 声道数 channelCount
 *       [12:16] 位深 bitDepth
 *   - 之后每帧 = [长度 u32le][PCM S16LE 数据]
 *   - 电脑端收到元数据后下发 1 字节语言码（0=zh_CN 1=en_US 2=ja_JP 3=ko_KR，
 *     供 Index 页文案跟随电脑端语言设置；旧版 HAP 忽略该字节，旧版电脑端不下发）
 *
 * 注意（开发时对照本机 SDK 头文件核对 API 名，SDK 版本间偶有差异）：
 *   - 枚举定义在 native_avscreen_capture_base.h（OH_AVScreenCaptureBufferType、
 *     OH_AVScreenCaptureStateCode、OH_AudioCaptureSourceType 等）
 *   - buffer 数据/格式访问在 native_buffer.h（OH_AVBuffer_GetAddr/GetSize/GetFormat）
 *   - 格式 key 在 native_avformat.h（OH_MD_KEY_SAMPLE_RATE / OH_MD_KEY_CHANNEL_COUNT）
 */

#include "napi/native_api.h"
#include <multimedia/player_framework/native_avscreen_capture.h>
#include <multimedia/player_framework/native_avscreen_capture_base.h>
#include <multimedia/player_framework/native_avscreen_capture_errors.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avbuffer_info.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avformat.h>

#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <cstring>
#include <cstdint>
#include <atomic>
#include <mutex>
#include <cstdio>

// ==================== 协议常量（与 AudioSyncService.java 一致）====================
static constexpr int PHONE_AUDIO_PORT = 9960;
static constexpr uint32_t MAGIC_NUMBER = 1381258049;
static constexpr int METADATA_SIZE = 16;
// ============================================================================

static OH_AVScreenCapture *g_capture = nullptr;
static int g_clientFd = -1;
static std::atomic<bool> g_running{false};
static std::atomic<bool> g_metaSent{false};
static pthread_t g_connThread{};
static std::mutex g_mutex;

// 授权成功（用户点允许）后回调 JS 静音：OnStateChange 跑在 native 采集线程，
// 跨线程调 JS 必须用 TSFN（napi_threadsafe_function）。
static napi_threadsafe_function g_onStartedTsfn = nullptr;
// 电脑端下发的语言码（0=zh 1=en 2=ja 3=ko）回调 JS 保存：ConnectLoop 读线程触发，经 TSFN 跨线程。
static napi_threadsafe_function g_onLangTsfn = nullptr;

static void StopCapture();

static void PutU32LE(uint8_t *dst, uint32_t v) {
    dst[0] = static_cast<uint8_t>(v & 0xff);
    dst[1] = static_cast<uint8_t>((v >> 8) & 0xff);
    dst[2] = static_cast<uint8_t>((v >> 16) & 0xff);
    dst[3] = static_cast<uint8_t>((v >> 24) & 0xff);
}

static void SendAll(int fd, const void *data, size_t len) {
    const uint8_t *p = static_cast<const uint8_t *>(data);
    while (len > 0) {
        ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
        if (n <= 0) {
            return;
        }
        p += n;
        len -= static_cast<size_t>(n);
    }
}

/** 发送 16 字节元数据（小端 u32 × 4） */
static void SendMeta(int fd, int sampleRate, int channelCount, int bitDepth) {
    uint8_t meta[METADATA_SIZE];
    PutU32LE(meta, MAGIC_NUMBER);
    PutU32LE(meta + 4, static_cast<uint32_t>(sampleRate));
    PutU32LE(meta + 8, static_cast<uint32_t>(channelCount));
    PutU32LE(meta + 12, static_cast<uint32_t>(bitDepth));
    SendAll(fd, meta, METADATA_SIZE);
}

/** 发送一帧 PCM：先 4 字节小端长度，再数据 */
static void SendFrame(int fd, const uint8_t *pcm, size_t len) {
    uint8_t hdr[4];
    PutU32LE(hdr, static_cast<uint32_t>(len));
    SendAll(fd, hdr, 4);
    SendAll(fd, pcm, len);
}

/**
 * 连接线程：作为 TCP 客户端连接 127.0.0.1:9960（hdc rport 的设备端监听），
 * 断线自动重连（每 500ms 重试）。
 * 注意方向：rport 在设备端监听 9960 并转发到电脑，应用必须主动 connect，
 * 不能自己监听 9960（会与 rport 冲突导致 TCP Port listen failed）。
 */
static void *ConnectLoop(void *) {
    while (g_running) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            break;
        }
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = htons(PHONE_AUDIO_PORT);
        if (connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0) {
            {
                std::lock_guard<std::mutex> lk(g_mutex);
                if (g_clientFd >= 0) {
                    close(g_clientFd);
                }
                g_clientFd = fd;
            }
            g_metaSent = false; // 新连接：等待下一音频帧时重新发送元数据
            printf("AudioCapture: connected to 127.0.0.1:%d\n", PHONE_AUDIO_PORT);
            // 连接建立后阻塞等待断开（read 返回 0 表示对端关闭）。
            // 电脑端在收到 16B 元数据后下发 1 字节语言码（供 Index 页文案跟随电脑端语言设置）：
            // 取首个字节，校验 0~3 后经 TSFN 回调 JS 保存；旧版电脑端不下发，read 阻塞不受影响。
            uint8_t buf[64];
            bool langHandled = false;
            while (g_running && read(fd, buf, sizeof(buf)) > 0) {
                if (!langHandled && g_onLangTsfn != nullptr && buf[0] <= 3) {
                    langHandled = true;
                    int *code = new int(buf[0]);
                    napi_call_threadsafe_function(g_onLangTsfn, code, napi_tsfn_blocking);
                }
            }
            close(fd);
            {
                std::lock_guard<std::mutex> lk(g_mutex);
                if (g_clientFd == fd) {
                    g_clientFd = -1;
                }
            }
        } else {
            close(fd);
        }
        for (int i = 0; i < 10 && g_running; i++) {
            usleep(100 * 1000); // 500ms 重试间隔
        }
    }
    return nullptr;
}

/** 数据回调：只处理音频 buffer，视频帧直接丢弃 */
static void OnBufferAvailable(OH_AVScreenCapture *capture, OH_AVBuffer *buffer,
                              OH_AVScreenCaptureBufferType bufferType, int64_t timestamp,
                              void *userData) {
    (void)capture;
    (void)timestamp;
    (void)userData;
    if (bufferType != OH_SCREEN_CAPTURE_BUFFERTYPE_AUDIO_INNER) {
        return;
    }
    std::lock_guard<std::mutex> lk(g_mutex);
    if (g_clientFd < 0 || !g_running) {
        return;
    }
    // 从 buffer 元数据读取音频格式（读不到用默认 48k/2ch/16bit，真机验证后校正）
    int32_t sampleRate = 48000;
    int32_t channelCount = 2;
    OH_AVFormat *format = OH_AVBuffer_GetParameter(buffer);
    if (format != nullptr) {
        OH_AVFormat_GetIntValue(format, OH_MD_KEY_AUD_SAMPLE_RATE, &sampleRate);
        OH_AVFormat_GetIntValue(format, OH_MD_KEY_AUD_CHANNEL_COUNT, &channelCount);
    }
    int bitDepth = 16; // 内录音源当前为 S16LE；如 buffer 提供位深 key 可改读

    OH_AVCodecBufferAttr attr{};
    if (OH_AVBuffer_GetBufferAttr(buffer, &attr) != AV_ERR_OK) {
        return;
    }
    if (attr.size <= 0) {
        return;
    }
    uint8_t *data = static_cast<uint8_t *>(OH_AVBuffer_GetAddr(buffer)) + attr.offset;
    if (data == nullptr) {
        return;
    }
    if (!g_metaSent.exchange(true)) {
        SendMeta(g_clientFd, sampleRate, channelCount, bitDepth);
    }
    SendFrame(g_clientFd, data, static_cast<size_t>(attr.size));
}

/** 状态回调：用户拒绝录屏授权/异常中断时停止采集，避免空转 */
static void OnStateChange(OH_AVScreenCapture *capture, OH_AVScreenCaptureStateCode stateCode,
                          void *userData) {
    (void)capture;
    (void)userData;
    switch (stateCode) {
        case OH_SCREEN_CAPTURE_STATE_STARTED:
            printf("AudioCapture: screen capture started (user authorized)\n");
            // 用户点允许后静音（JS 侧 setVolume(0)）：时机见 AudioCaptureAbility.ets
            if (g_onStartedTsfn != nullptr) {
                napi_call_threadsafe_function(g_onStartedTsfn, nullptr, napi_tsfn_blocking);
            }
            break;
        case OH_SCREEN_CAPTURE_STATE_CANCELED:
            printf("AudioCapture: user denied screen capture authorization\n");
            StopCapture();
            break;
        case OH_SCREEN_CAPTURE_STATE_INTERRUPTED_BY_OTHER:
        case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_CALL:
        case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_USER_SWITCHES:
            printf("AudioCapture: capture interrupted, state=%d\n", static_cast<int>(stateCode));
            StopCapture();
            break;
        default:
            break;
    }
}

static void OnError(OH_AVScreenCapture *capture, int32_t errorCode, void *userData) {
    (void)capture;
    (void)userData;
    printf("AudioCapture: error %d\n", errorCode);
}

/** 停止采集并清理所有资源（幂等） */
static void StopCapture() {
    g_running = false;
    if (g_onStartedTsfn != nullptr) {
        napi_release_threadsafe_function(g_onStartedTsfn, napi_tsfn_abort);
        g_onStartedTsfn = nullptr;
    }
    if (g_onLangTsfn != nullptr) {
        napi_release_threadsafe_function(g_onLangTsfn, napi_tsfn_abort);
        g_onLangTsfn = nullptr;
    }
    if (g_capture != nullptr) {
        OH_AVScreenCapture_StopScreenCapture(g_capture);
        OH_AVScreenCapture_Release(g_capture);
        g_capture = nullptr;
    }
    {
        std::lock_guard<std::mutex> lk(g_mutex);
        if (g_clientFd >= 0) {
            close(g_clientFd);
            g_clientFd = -1;
        }
    }
    g_metaSent = false;
}

/** napi: startCapture() -> number（0 成功；非 0 失败原因见 stderr/日志） */
static napi_value StartCapture(napi_env env, napi_callback_info info) {
    if (g_running) {
        napi_value ok;
        napi_create_int32(env, 0, &ok);
        return ok;
    }
    g_running = true;
    pthread_create(&g_connThread, nullptr, ConnectLoop, nullptr);

    OH_AudioCaptureInfo innerInfo{};
    innerInfo.audioSampleRate = 48000;
    innerInfo.audioChannels = 2;
    innerInfo.audioSource = OH_ALL_PLAYBACK; // 内录音源（采集系统所有播放声音，不含麦克风）

    OH_AVScreenCaptureConfig config{};
    config.captureMode = OH_CAPTURE_HOME_SCREEN;
    config.dataType = OH_ORIGINAL_STREAM;
    config.audioInfo.innerCapInfo = innerInfo;
    // videoInfo 有意不配置：只采音频，减少手机端开销。
    // 若个别系统版本 Init 校验要求 videoInfo 非空，补一份小分辨率配置即可。

    g_capture = OH_AVScreenCapture_Create();
    if (g_capture == nullptr) {
        printf("AudioCapture: create AVScreenCapture failed\n");
        StopCapture();
        napi_value fail;
        napi_create_int32(env, -2, &fail);
        return fail;
    }
    OH_AVScreenCapture_Init(g_capture, config);
    OH_AVScreenCapture_SetErrorCallback(g_capture, OnError, nullptr);
    OH_AVScreenCapture_SetStateCallback(g_capture, OnStateChange, nullptr);
    OH_AVScreenCapture_SetDataCallback(g_capture, OnBufferAvailable, nullptr);
    int32_t rc = OH_AVScreenCapture_StartScreenCapture(g_capture);
    if (rc != AV_SCREEN_CAPTURE_ERR_OK) {
        printf("AudioCapture: start failed rc=%d\n", rc);
        StopCapture();
        napi_value fail;
        napi_create_int32(env, -3, &fail);
        return fail;
    }
    napi_value ok;
    napi_create_int32(env, 0, &ok);
    return ok;
}

/** napi: stopCapture() -> void */
static napi_value StopCaptureNapi(napi_env env, napi_callback_info info) {
    StopCapture();
    return nullptr;
}

/**
 * napi: registerOnCaptureStarted(cb) -> void
 * 注册"用户已授权录屏"回调：OnStateChange STARTED 时在 JS 线程调用（TSFN）。
 * 每次 startCapture 前由 JS 侧注册一次；重复注册覆盖旧回调。
 */
static void CallJsOnStarted(napi_env env, napi_value js_cb, void *context, void *data) {
    (void)context;
    (void)data;
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    napi_value result;
    napi_call_function(env, undefined, js_cb, 0, nullptr, &result);
}

static napi_value RegisterOnCaptureStarted(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value cb;
    if (napi_get_cb_info(env, info, &argc, &cb, nullptr, nullptr) != napi_ok || argc < 1) {
        return nullptr;
    }
    napi_value resource_name;
    napi_create_string_utf8(env, "onCaptureStarted", NAPI_AUTO_LENGTH, &resource_name);
    napi_create_threadsafe_function(env, cb, nullptr, resource_name, 0, 1, nullptr, nullptr,
                                    nullptr, CallJsOnStarted, &g_onStartedTsfn);
    return nullptr;
}

/**
 * napi: registerOnLanguage(cb) -> void
 * 注册"电脑端下发语言码"回调：ConnectLoop 收到语言字节后在 JS 线程调用（TSFN），
 * JS 侧保存到 Preferences 供 Index 页读取。每次连接前由 JS 侧注册一次；重复注册覆盖旧回调。
 */
static void CallJsOnLang(napi_env env, napi_value js_cb, void *context, void *data) {
    (void)context;
    int code = -1;
    if (data != nullptr) {
        code = *static_cast<int *>(data);
        delete static_cast<int *>(data);
    }
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    napi_value arg;
    napi_create_int32(env, code, &arg);
    napi_value result;
    napi_call_function(env, undefined, js_cb, 1, &arg, &result);
}

static napi_value RegisterOnLanguage(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value cb;
    if (napi_get_cb_info(env, info, &argc, &cb, nullptr, nullptr) != napi_ok || argc < 1) {
        return nullptr;
    }
    napi_value resource_name;
    napi_create_string_utf8(env, "onLanguage", NAPI_AUTO_LENGTH, &resource_name);
    napi_create_threadsafe_function(env, cb, nullptr, resource_name, 0, 1, nullptr, nullptr,
                                    nullptr, CallJsOnLang, &g_onLangTsfn);
    return nullptr;
}

static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"startCapture", nullptr, StartCapture, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopCapture", nullptr, StopCaptureNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registerOnCaptureStarted", nullptr, RegisterOnCaptureStarted, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registerOnLanguage", nullptr, RegisterOnLanguage, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterModule() {
    napi_module_register(&module);
}
