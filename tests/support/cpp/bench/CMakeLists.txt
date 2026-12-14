if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

if(WIN32)
    set(ledger_kind STATIC)
else()
    set(ledger_kind SHARED)
endif()
add_library(rasm-bench-ledger ${ledger_kind} ledger.cpp)
target_sources(rasm-bench-ledger PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ledger.h)

add_library(rasm-bench STATIC barriers.cpp measurement.cpp runner.cpp)
target_link_libraries(rasm-bench PUBLIC benchmark::benchmark PRIVATE rasm-bench-ledger)
target_sources(
    rasm-bench
    PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES barriers.hpp deterministic_lcg.hpp host.hpp measurement.hpp oracle.hpp reading.hpp runner.hpp
)

if(NOT WIN32 AND NOT "address" IN_LIST RASM_SANITIZERS AND NOT "thread" IN_LIST RASM_SANITIZERS)
    add_library(rasm-bench-interposer SHARED)
    target_link_libraries(rasm-bench-interposer PRIVATE rasm-bench-ledger)
    add_dependencies(rasm-bench rasm-bench-interposer)
    set(counting_value "$<TARGET_FILE:rasm-bench-interposer>")
elseif(WIN32)
    set(counting_value "1")
endif()

if(APPLE)
    enable_language(OBJCXX)
    find_library(foundation_framework Foundation NO_CACHE REQUIRED)
    find_library(iokit_framework IOKit NO_CACHE REQUIRED)
    target_sources(rasm-bench-ledger PRIVATE objc_traffic.hpp)
    target_sources(rasm-bench PRIVATE host_apple.mm)
    target_link_libraries(rasm-bench PRIVATE "${foundation_framework}" "${iokit_framework}")
    set(counting_variable DYLD_INSERT_LIBRARIES)
    if(TARGET rasm-bench-interposer)
        find_library(objc_library objc NO_CACHE REQUIRED)
        target_sources(rasm-bench-interposer PRIVATE interposer_apple.cpp)
        target_link_libraries(rasm-bench-interposer PRIVATE "${objc_library}")
    endif()
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    target_sources(rasm-bench PRIVATE host_linux.cpp)
    set(counting_variable LD_PRELOAD)
    if(TARGET rasm-bench-interposer)
        enable_language(C)
        target_sources(rasm-bench-interposer PRIVATE interposer_linux.c)
        set_property(SOURCE interposer_linux.c PROPERTY COMPILE_DEFINITIONS _GNU_SOURCE)
    endif()
else()
    target_sources(rasm-bench PRIVATE host_generic.cpp)
    set(counting_variable RASM_BENCH_COUNTING)
    target_compile_definitions(rasm-bench-ledger PRIVATE "RASM_BENCH_COUNTING_VARIABLE=\"${counting_variable}\"")
endif()
target_compile_definitions(rasm-bench PRIVATE "RASM_BENCH_COUNTING_VARIABLE=\"${counting_variable}\"" "RASM_BENCH_COUNTING_VALUE=\"${counting_value}\"")
