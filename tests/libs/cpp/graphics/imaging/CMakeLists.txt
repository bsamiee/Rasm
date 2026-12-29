project(rasm-imaging-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-imaging rasm-test-operations TIMEOUT 600)
test_package(rasm-imaging)
