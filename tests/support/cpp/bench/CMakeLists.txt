if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-bench STATIC allocation_tracker.cpp barriers.cpp pmu_counters.cpp)
target_link_libraries(rasm-bench PUBLIC benchmark::benchmark PRIVATE magic_enum::magic_enum)

if(APPLE)
    enable_language(OBJCXX)
    find_library(foundation_framework Foundation NO_CACHE REQUIRED)
    find_library(iokit_framework IOKit NO_CACHE REQUIRED)

    find_library(objc_library objc NO_CACHE REQUIRED)
    add_library(rasm-bench-interposer SHARED interposer.cpp interposer_state.cpp)
    target_link_libraries(rasm-bench-interposer PRIVATE "${objc_library}")
    target_sources(rasm-bench-interposer PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES interposer.h)

    target_sources(rasm-bench PRIVATE host.mm)
    target_link_libraries(rasm-bench PUBLIC rasm-bench-interposer PRIVATE "${foundation_framework}" "${iokit_framework}")
else()
    target_sources(rasm-bench PRIVATE host.cpp interposer_state.cpp)
endif()

target_sources(
    rasm-bench
    PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES allocation_tracker.hpp barriers.hpp deterministic_lcg.hpp host.hpp interposer.h oracle.hpp pmu_counters.hpp runner.hpp
)

if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    enable_language(C)
    set_property(SOURCE pmu_linux.c interposer_linux.c PROPERTY COMPILE_DEFINITIONS _DEFAULT_SOURCE)
    if(TARGET PFM::libpfm)
        target_compile_definitions(rasm-bench PRIVATE BENCHMARK_HAS_LIBPFM)
    endif()
    target_sources(rasm-bench PRIVATE pmu_linux.c PUBLIC FILE_SET HEADERS FILES pmu_linux.h)
    if(NOT "address" IN_LIST TOOLCHAIN_SANITIZERS AND NOT "thread" IN_LIST TOOLCHAIN_SANITIZERS)
        target_sources(rasm-bench PRIVATE interposer_linux.c)
        foreach(
            symbol
            IN
            ITEMS malloc calloc realloc aligned_alloc posix_memalign free pthread_mutex_lock
        )
            target_link_options(rasm-bench INTERFACE "LINKER:--wrap=${symbol}")
        endforeach()
    endif()
endif()
