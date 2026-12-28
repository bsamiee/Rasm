project(rasm-imaging-bench LANGUAGES CXX OBJCXX)

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/shading/listing/listing.cmake")

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_metal_benchmark(${PROJECT_NAME} LIBRARIES rasm-imaging rasm-scheduling)
target_presets(${PROJECT_NAME} graphics/imaging/film graphics/imaging/print graphics/imaging/video)
