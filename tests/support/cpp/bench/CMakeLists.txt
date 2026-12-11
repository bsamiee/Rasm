if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-bench LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

if(APPLE)
    add_library(rasm-bench-interposer SHARED interposer.c interposer_state.cpp)
    target_sources(rasm-bench-interposer PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES interposer.h)
    set_target_properties(rasm-bench-interposer PROPERTIES INSTALL_RPATH "@loader_path")

    add_library(rasm-bench STATIC allocation_tracker.cpp barriers.cpp pmu_counters.cpp)
    target_link_libraries(rasm-bench PUBLIC benchmark::benchmark rasm-bench-interposer)
else()
    add_library(rasm-bench STATIC allocation_tracker.cpp barriers.cpp interposer_state.cpp pmu_counters.cpp)
    target_link_libraries(rasm-bench PUBLIC benchmark::benchmark)
endif()

target_sources(
    rasm-bench
    PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES allocation_tracker.hpp barriers.hpp deterministic_lcg.hpp interposer.h oracle.hpp pmu_counters.hpp runner.hpp
)
