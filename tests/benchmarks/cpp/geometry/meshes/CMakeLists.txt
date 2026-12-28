project(rasm-meshes-bench LANGUAGES CXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_benchmark(${PROJECT_NAME} LIBRARIES rasm-test-meshes)
