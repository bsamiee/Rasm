project(rasm-reconstruction-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(${PROJECT_NAME} history_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-test-metal rasm-reconstruction rasm-imaging-shaders rasm-shading)
target_metallib(${PROJECT_NAME} INCLUDE_TARGETS rasm-reconstruction)
catch2_suite(${PROJECT_NAME} GPU TIMEOUT 60)
