cmake_minimum_required(VERSION 3.20)
project(embr LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_BUILD_RPATH_USE_LINK_PATH TRUE)
list(APPEND CMAKE_PREFIX_PATH
    "$ENV{HOME}/.local/ngtcp2"
    "$ENV{HOME}/.local/wolfssl"
    "$ENV{HOME}/.local/isa-l_crypto")
set(PKG_CONFIG_PATH_SAVE "$ENV{PKG_CONFIG_PATH}")
set(ENV{PKG_CONFIG_PATH}
    "$ENV{HOME}/.local/wolfssl/lib/pkgconfig:$ENV{HOME}/.local/ngtcp2/lib/pkgconfig:$ENV{HOME}/.local/isa-l_crypto/lib/pkgconfig:${PKG_CONFIG_PATH_SAVE}")

find_package(OpenSSL REQUIRED)
find_package(PkgConfig REQUIRED)
find_package(Threads REQUIRED)

set(PKG_CONFIG_USE_CMAKE_PREFIX_PATH TRUE)

pkg_check_modules(URING REQUIRED liburing>=2.4)
pkg_check_modules(NGTCP2 REQUIRED IMPORTED_TARGET libngtcp2)
pkg_check_modules(NGTCP2_CRYPTO_WS REQUIRED IMPORTED_TARGET libngtcp2_crypto_wolfssl)
pkg_check_modules(WOLFSSL REQUIRED IMPORTED_TARGET wolfssl)
# optional: SHA-256 of several chunks side by side in SIMD lanes; without it chunks are hashed one by one
pkg_check_modules(ISAL_CRYPTO IMPORTED_TARGET libisal_crypto)

include(FetchContent)

FetchContent_Declare(httplib
        GIT_REPOSITORY https://github.com/yhirose/cpp-httplib.git
        GIT_TAG v0.16.0
)
FetchContent_MakeAvailable(httplib)

FetchContent_Declare(googletest
        GIT_REPOSITORY https://github.com/google/googletest.git
        GIT_TAG v1.14.0
)
FetchContent_MakeAvailable(googletest)

# Transport lib
add_library(transport
        src/transport/tcp_server.cpp
        src/transport/tcp_client.cpp
        src/transport/tcp_transport.cpp
        src/transport/udp_transport.cpp
        src/transport/udp_data_client.cpp
        src/transport/udp_data_server.cpp
        src/util/io_uring_ctx.cpp
        src/transport/quic_client.cpp
        src/transport/quic_transport.cpp
        src/transport/quic_server.cpp
        src/transport/quic_egress.cpp
)
target_include_directories(transport PUBLIC src)
target_include_directories(transport PUBLIC ${URING_INCLUDE_DIRS})
target_link_libraries(transport PUBLIC ${URING_LIBRARIES})
target_link_libraries(transport PRIVATE
        PkgConfig::NGTCP2
        PkgConfig::NGTCP2_CRYPTO_WS
        PkgConfig::WOLFSSL
)
target_compile_definitions(transport PRIVATE _GNU_SOURCE)

# Core lib
add_library(core
        src/core/protocol.cpp
        src/core/push.cpp
        src/core/pull.cpp
        src/core/hash.cpp
        src/core/chunk_manager.cpp
        src/core/partial_file.cpp
)
target_link_libraries(core PUBLIC transport OpenSSL::Crypto)
target_include_directories(core PUBLIC src)
target_compile_definitions(core PRIVATE _GNU_SOURCE)
option(EMBR_BENCH_RECEIVE_ONLY "Allow fresh benchmark pulls with external verification" OFF)
if(EMBR_BENCH_RECEIVE_ONLY)
    target_compile_definitions(core PRIVATE EMBR_BENCH_RECEIVE_ONLY)
endif()
if(ISAL_CRYPTO_FOUND)
    target_link_libraries(core PRIVATE PkgConfig::ISAL_CRYPTO)
    target_compile_definitions(core PRIVATE EMBR_HAVE_ISAL_CRYPTO)
endif()

# Tracker lib
add_library(tracker
        src/tracker/tracker_client.cpp
        src/tracker/token_store.cpp
        src/tracker/tracker_handlers.cpp
        src/tracker/tracker_server.cpp
)
target_link_libraries(tracker PUBLIC core httplib::httplib OpenSSL::SSL OpenSSL::Crypto)
target_include_directories(tracker PUBLIC src)

# CLI lib
add_library(cli
        src/cli/push_cli.cpp
        src/cli/pull_cli.cpp
        src/cli/tracker_cli.cpp
        src/cli/trust_cli.cpp
        src/bench/latency.cpp
        src/cli/bench.cpp
)
target_link_libraries(cli PUBLIC core tracker)
target_include_directories(cli PUBLIC src)

# Main bin
add_executable(embr src/main.cpp)
target_link_libraries(embr PRIVATE cli)

# Bench
add_executable(erasure_cost bench/erasure_cost.cpp)
target_link_libraries(erasure_cost PRIVATE core)

# Test
add_executable(embr_test
        tests/test_protocol.cpp
        tests/test_tcp.cpp
        tests/test_udp.cpp
        tests/test_resume.cpp
        tests/test_tracker.cpp
        tests/test_hash_parallel.cpp
        tests/test_quic.cpp
        tests/test_egress.cpp
)
target_link_libraries(embr_test PRIVATE core tracker GTest::gtest_main Threads::Threads
        PkgConfig::NGTCP2 PkgConfig::NGTCP2_CRYPTO_WS PkgConfig::WOLFSSL)
# Observe calls in the static transport archive from the test executable only.
include(CheckLinkerFlag)
check_linker_flag(CXX "LINKER:--wrap=ngtcp2_conn_writev_stream_versioned" EMBR_CAN_WRAP_QUIC)
if(EMBR_CAN_WRAP_QUIC AND NOT BUILD_SHARED_LIBS)
    target_link_options(embr_test PRIVATE "LINKER:--wrap=ngtcp2_conn_writev_stream_versioned")
    target_compile_definitions(embr_test PRIVATE EMBR_CHECK_QUIC_RETRY)
endif()

include(GoogleTest)
gtest_discover_tests(embr_test
        DISCOVERY_MODE PRE_TEST
        PROPERTIES TIMEOUT 30
)