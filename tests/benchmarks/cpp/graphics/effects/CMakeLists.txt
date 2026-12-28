project(rasm-effects-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_metal_benchmark(${PROJECT_NAME} LIBRARIES rasm-graphics)
