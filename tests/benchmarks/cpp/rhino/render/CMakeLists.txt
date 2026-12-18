if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-render-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-render-bench main.mm)
target_link_libraries(rasm-rhino-render-bench PRIVATE rasm-rhino-bench rasm-bench)
reuse_rhino_headers(rasm-rhino-render-bench)
