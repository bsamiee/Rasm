project(rasm-viewport-shader-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-viewport-shader-tests reconstruction/history_test.mm)
target_link_libraries(rasm-viewport-shader-tests PRIVATE rasm-test-metal rasm-viewport-shaders rasm-imaging-shaders rasm-shading)
target_metallib(rasm-viewport-shader-tests INCLUDE_TARGETS rasm-viewport-shaders)
catch2_suite(rasm-viewport-shader-tests GPU TIMEOUT 60)
