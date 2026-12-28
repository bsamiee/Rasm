project(rasm-charts-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-charts rasm-test-operations)
test_package(rasm-charts)
