if(
    NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES
    OR NOT TARGET rasm-rhino-runtime
    OR NOT TARGET rasm-bench-support
    OR NOT APPLE
)
    return()
endif()

find_package(rhino_sdk_cpp QUIET)
if(NOT rhino_sdk_cpp_FOUND)
    return()
endif()

project(rasm-rhino-display-eval-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-display-eval-bench main.cpp)
target_include_directories(
    rasm-rhino-display-eval-bench
    PRIVATE "${CMAKE_SOURCE_DIR}/libs/cpp"
)
target_include_directories(
    rasm-rhino-display-eval-bench
    SYSTEM
    PRIVATE "${rhino_sdk_cpp_INCLUDE_DIR}/../openNURBS"
)
target_compile_definitions(
    rasm-rhino-display-eval-bench
    PRIVATE OPENNURBS_IMPORTS ON_RUNTIME_APPLE
)
target_link_libraries(
    rasm-rhino-display-eval-bench
    PRIVATE
        rasm-rhino-runtime
        rhino_sdk_cpp::OpenNURBS
        magic_enum::magic_enum
        rasm-bench-support
)
set_target_properties(
    rasm-rhino-display-eval-bench
    PROPERTIES
        BUILD_RPATH
            "/Applications/Rhino 9.app/Contents/MacOS;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
