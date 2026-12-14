if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-document-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-document-bench main.mm overrides.mm text_outlines.mm)
target_link_libraries(rasm-rhino-document-bench PRIVATE rasm-rhino-bench rasm-bench)
target_precompile_headers(rasm-rhino-document-bench REUSE_FROM rasm-rhino-core)
