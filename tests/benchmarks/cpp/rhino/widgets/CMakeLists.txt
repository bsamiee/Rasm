project(rasm-rhino-widgets-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_rhino_benchmark(${PROJECT_NAME} LIBRARIES rasm-rhino-scene-fixture)
