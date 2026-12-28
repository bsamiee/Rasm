project(rasm-imaging-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-imaging rasm-test-operations)
test_package(rasm-imaging)
