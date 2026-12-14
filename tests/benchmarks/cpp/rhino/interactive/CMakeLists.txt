if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-interactive-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(
    rasm-rhino-interactive-bench
    main.mm
    checks.mm
    evaluation.mm
    hosts.mm
    lists.mm
    picking.mm
)
target_link_libraries(rasm-rhino-interactive-bench PRIVATE rasm-rhino-bench rasm-bench)
target_precompile_headers(rasm-rhino-interactive-bench REUSE_FROM rasm-rhino-core)
