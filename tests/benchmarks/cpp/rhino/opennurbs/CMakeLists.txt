if(
    NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES
    OR NOT TARGET rasm-bench-support
    OR NOT APPLE
)
    return()
endif()

find_package(rhino_sdk_cpp QUIET)
if(NOT rhino_sdk_cpp_FOUND)
    return()
endif()

project(rasm-rhino-opennurbs-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-opennurbs-bench main.cpp)
target_include_directories(
    rasm-rhino-opennurbs-bench
    SYSTEM
    PRIVATE "${rhino_sdk_cpp_INCLUDE_DIR}/../openNURBS"
)
target_compile_definitions(
    rasm-rhino-opennurbs-bench
    PRIVATE OPENNURBS_IMPORTS ON_RUNTIME_APPLE
)
target_link_libraries(
    rasm-rhino-opennurbs-bench
    PRIVATE rhino_sdk_cpp::OpenNURBS rasm-bench-support
)
set_target_properties(
    rasm-rhino-opennurbs-bench
    PROPERTIES
        BUILD_RPATH
            "/Applications/Rhino 9.app/Contents/MacOS;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
