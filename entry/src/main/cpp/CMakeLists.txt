cmake_minimum_required(VERSION 3.5.0)
project(audio_capture)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include)

# HarmonyOS SDK 系统头文件（napi/multimedia 等）：hvigor 默认只注入 hms sysroot，
# 这里补充 openharmony native sysroot（DEVECO_SDK_HOME 由 hvigorw/IDE 注入）
if(DEFINED ENV{DEVECO_SDK_HOME})
    include_directories($ENV{DEVECO_SDK_HOME}/default/openharmony/native/sysroot/usr/include)
endif()

add_library(entry SHARED audio_capture.cpp)

target_link_libraries(entry PUBLIC
    libace_napi.z.so
    libnative_avscreen_capture.so
    libnative_buffer.so
    libnative_media_core.so
    libnative_media_codecbase.so
)
