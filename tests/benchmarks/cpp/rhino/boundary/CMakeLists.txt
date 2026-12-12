if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-rhino-abi OR NOT TARGET rasm-bench)
    return()
endif()

project(rasm-rhino-boundary-bench LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-boundary-bench main.cpp)
target_link_libraries(rasm-rhino-boundary-bench PRIVATE rasm-rhino-abi rasm-bench)
