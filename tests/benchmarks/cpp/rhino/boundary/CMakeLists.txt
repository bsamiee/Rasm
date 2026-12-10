if(
    NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES
    OR NOT TARGET rasm-rhino-runtime
    OR NOT TARGET rasm-bench-support
)
    return()
endif()

project(rasm-rhino-boundary-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-boundary-bench main.cpp)
target_link_libraries(
    rasm-rhino-boundary-bench
    PRIVATE rasm-rhino-runtime rasm-bench-support
)
