cmake_minimum_required(VERSION 3.5.0)
project(proxyhub_vtun LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(proxyhub_vtun SHARED
    virtual_tun_bridge.cpp
    socket_protector.cpp
    napi_bridge.cpp
)

target_compile_definitions(proxyhub_vtun PRIVATE _GNU_SOURCE)
target_compile_options(proxyhub_vtun PRIVATE -O2)
target_include_directories(proxyhub_vtun PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(proxyhub_vtun PUBLIC ace_napi.z hilog_ndk.z net_connection)
