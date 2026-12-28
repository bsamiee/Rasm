project(rasm-rhino-values-bench LANGUAGES CXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_benchmark(${PROJECT_NAME} LIBRARIES rasm-rhino-abi)
