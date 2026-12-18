if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-interactive-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(
    rasm-rhino-interactive-bench
    main.mm
    labels.mm
    lists.mm
    magnets.mm
    picking.mm
)
target_sources(rasm-rhino-interactive-bench PRIVATE FILE_SET HEADERS FILES scene.hpp)
target_link_libraries(rasm-rhino-interactive-bench PRIVATE rasm-rhino-bench rasm-bench)
target_link_options(rasm-rhino-interactive-bench PRIVATE "SHELL:-framework CoreFoundation")
reuse_rhino_headers(rasm-rhino-interactive-bench)
