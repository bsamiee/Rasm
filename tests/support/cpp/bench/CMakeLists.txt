if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-bench-support LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-bench-support STATIC allocation_tracker.cpp pmu_counters.cpp)
target_sources(
    rasm-bench-support
    PUBLIC
        FILE_SET HEADERS
        BASE_DIRS ..
        FILES allocation_tracker.hpp barriers.hpp deterministic_lcg.hpp pmu_counters.hpp
)
target_link_libraries(rasm-bench-support PUBLIC benchmark::benchmark)
