project(rasm-simulation-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-simulation rasm-test-operations TIMEOUT 120)
test_package(rasm-simulation)
