if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-modeling-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-modeling-bench main.mm meshes.mm cages.mm morphs.mm)
target_link_libraries(rasm-rhino-modeling-bench PRIVATE rasm-rhino-bench rasm-bench)
target_precompile_headers(rasm-rhino-modeling-bench REUSE_FROM rasm-rhino-core)
