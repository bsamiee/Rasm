project(rasm-viewport-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-viewport rasm-test-meshes rasm-test-operations)
test_package(rasm-viewport)
