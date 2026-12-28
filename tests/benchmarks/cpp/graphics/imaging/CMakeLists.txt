project(rasm-imaging-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_metal_benchmark(${PROJECT_NAME} LIBRARIES rasm-graphics)
target_presets(
    ${PROJECT_NAME}
    graphics/imaging/analysis
    graphics/imaging/camera
    graphics/imaging/film
    graphics/imaging/painting
    graphics/imaging/print
    graphics/imaging/video
)
