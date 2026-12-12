if(NOT TARGET rasm-rhino-bench OR NOT TARGET rasm-bench)
    return()
endif()

project(rasm-rhino-sdk-pipeline-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-sdk-pipeline-bench main.mm)
target_link_libraries(rasm-rhino-sdk-pipeline-bench PRIVATE rasm-rhino-bench rasm-bench)
set_property(TARGET rasm-rhino-sdk-pipeline-bench APPEND PROPERTY BUILD_RPATH ${rhino_sdk_cpp_RUNTIME_PATHS})
