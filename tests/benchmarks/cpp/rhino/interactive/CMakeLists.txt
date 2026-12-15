if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-interactive-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(
    rasm-rhino-interactive-bench
    main.mm
    edge_slides.mm
    hosts.mm
    lists.mm
    picking.mm
)
target_sources(rasm-rhino-interactive-bench PRIVATE FILE_SET HEADERS FILES cases.hpp display_lists.hpp)
target_link_libraries(rasm-rhino-interactive-bench PRIVATE rasm-rhino-bench rasm-bench)
reuse_rhino_headers(rasm-rhino-interactive-bench)
