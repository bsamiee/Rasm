if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-events-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-events-bench main.mm watchers.mm)
target_link_libraries(rasm-rhino-events-bench PRIVATE rasm-rhino-bench rasm-bench)
reuse_rhino_headers(rasm-rhino-events-bench)
