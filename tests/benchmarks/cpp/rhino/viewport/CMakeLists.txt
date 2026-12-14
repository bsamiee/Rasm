if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-viewport-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-viewport-bench main.mm channels.mm depth_image.mm)
target_link_libraries(rasm-rhino-viewport-bench PRIVATE rasm-rhino-bench rasm-bench)
target_precompile_headers(rasm-rhino-viewport-bench REUSE_FROM rasm-rhino-core)
