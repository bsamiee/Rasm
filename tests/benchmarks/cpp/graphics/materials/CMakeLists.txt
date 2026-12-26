project(rasm-material-shaders-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_executable(rasm-material-shaders-bench bake.mm)
target_link_libraries(rasm-material-shaders-bench PRIVATE rasm-bench rasm-bench-metal rasm-test-material)
