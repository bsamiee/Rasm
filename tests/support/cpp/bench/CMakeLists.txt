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

    add_library(rasm-bench-interposer SHARED interposer.cpp interposer_state.cpp)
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
