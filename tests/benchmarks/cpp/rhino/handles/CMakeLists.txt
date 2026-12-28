project(rasm-rhino-handles-bench LANGUAGES CXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_benchmark(${PROJECT_NAME} LIBRARIES "$<COMPILE_ONLY:rasm-rhino-objects>")
