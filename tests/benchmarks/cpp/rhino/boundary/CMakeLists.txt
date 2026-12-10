if(
    NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES
    OR NOT TARGET rasm-rhino-runtime
)
    return()
endif()

project(rasm-rhino-boundary-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-boundary-bench main.cpp ../../runner.cpp)
target_sources(
    rasm-rhino-boundary-bench
    PRIVATE
        FILE_SET HEADERS
        BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/../.."
        FILES "${CMAKE_CURRENT_SOURCE_DIR}/../../runner.hpp"
)
target_link_libraries(
    rasm-rhino-boundary-bench
    PRIVATE rasm-rhino-runtime benchmark::benchmark
)
