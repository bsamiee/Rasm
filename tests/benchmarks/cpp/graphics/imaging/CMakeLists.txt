project(rasm-imaging-bench LANGUAGES CXX OBJCXX)

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/shading/listing/listing.cmake")

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_metal_benchmark(${PROJECT_NAME} LIBRARIES rasm-graphics)
target_presets(${PROJECT_NAME} graphics/imaging/analysis graphics/imaging/camera graphics/imaging/print)
