if(NOT TARGET rasm-bench-metal OR NOT TARGET rasm-effects-layouts)
    return()
endif()

project(rasm-imaging-shaders-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_executable(
    rasm-imaging-shaders-bench
    main.mm
    surfaces.mm
    optics.mm
    procedural.mm
    finish.mm
    analysis.mm
    color.mm
    present.mm
)
target_sources(rasm-imaging-shaders-bench PRIVATE FILE_SET HEADERS FILES surfaces.hpp)
target_link_libraries(rasm-imaging-shaders-bench PRIVATE rasm-imaging-shaders rasm-shading rasm-bench rasm-bench-metal)
target_metallib(rasm-imaging-shaders-bench DEFINITION IMAGING_METALLIB INCLUDE_TARGETS rasm-imaging-shaders)
