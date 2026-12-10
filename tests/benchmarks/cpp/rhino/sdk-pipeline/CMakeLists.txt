if(NOT TARGET rasm-rhino-bench-production OR NOT TARGET rasm-bench-support)
    return()
endif()

project(rasm-rhino-sdk-pipeline-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-sdk-pipeline-bench main.mm)
target_link_libraries(rasm-rhino-sdk-pipeline-bench PRIVATE rasm-rhino-bench-production rasm-bench-support)
set_target_properties(
    rasm-rhino-sdk-pipeline-bench
    PROPERTIES BUILD_RPATH "/Applications/Rhino 9.app/Contents/Frameworks;/Applications/Rhino 9.app/Contents/MacOS;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
