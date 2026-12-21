cmake_minimum_required(VERSION 3.16)
project(openuu_ohos LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

set(OPENUU_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../..")
set(OPENUU_RUST_LIB "${OPENUU_ROOT}/target/aarch64-unknown-linux-ohos/release/libopenuu_core.a")

if(NOT EXISTS "${OPENUU_RUST_LIB}")
    message(FATAL_ERROR "Missing Rust staticlib at ${OPENUU_RUST_LIB}. Run ./scripts/build-ohos.sh first.")
endif()

add_library(openuu_ohos SHARED
    openuu_napi.cpp
)

target_include_directories(openuu_ohos PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

target_compile_options(openuu_ohos PRIVATE
    -O2
    -ffunction-sections
    -fdata-sections
    -fvisibility=hidden
)

target_link_options(openuu_ohos PRIVATE
    -Wl,--gc-sections
    -Wl,--exclude-libs,ALL
    -Wl,-s
)

target_link_libraries(openuu_ohos PUBLIC
    "${OPENUU_RUST_LIB}"
    libace_napi.z.so
    libhilog_ndk.z.so
    libnative_window.so
    libnative_buffer.so
    libnative_media_core.so
    libnative_media_codecbase.so
    libnative_media_vdec.so
    libnative_media_acodec.so
    libohaudio.so
    pthread
    dl
    m
)
