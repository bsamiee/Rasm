if(NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-interactive-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_rhino_benchmark(
    main.mm
    labels.mm
    lists.mm
    magnets.mm
    picking.mm
)
target_sources(${PROJECT_NAME} PRIVATE FILE_SET HEADERS FILES scene.hpp)
