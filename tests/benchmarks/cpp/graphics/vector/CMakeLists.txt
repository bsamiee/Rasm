project(rasm-vector-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_metal_benchmark(${PROJECT_NAME} LIBRARIES rasm-graphics rasm-test-operations)
