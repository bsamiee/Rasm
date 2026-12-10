if(
    NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES
    OR NOT TARGET rasm-bench-support
    OR NOT APPLE
)
    return()
endif()

find_package(rhino_sdk_cpp QUIET)
if(NOT rhino_sdk_cpp_FOUND OR NOT TARGET rhino_sdk_cpp::OpenNURBS)
    return()
endif()

project(rasm-rhino-sdk-pipeline-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-sdk-pipeline-bench main.cpp)
target_include_directories(
    rasm-rhino-sdk-pipeline-bench
    SYSTEM
    PRIVATE "${rhino_sdk_cpp_INCLUDE_DIR}/../openNURBS"
)
target_compile_definitions(
    rasm-rhino-sdk-pipeline-bench
    PRIVATE OPENNURBS_IMPORTS ON_RUNTIME_APPLE
)
target_link_libraries(
    rasm-rhino-sdk-pipeline-bench
    PRIVATE rhino_sdk_cpp::OpenNURBS rasm-bench-support
)
set_target_properties(
    rasm-rhino-sdk-pipeline-bench
    PROPERTIES
        BUILD_RPATH
            "/Applications/Rhino 9.app/Contents/MacOS;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
