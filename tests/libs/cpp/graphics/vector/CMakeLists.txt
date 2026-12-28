project(rasm-vector-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-vector rasm-vector-pictures rasm-test-operations)
test_package(rasm-vector)
test_package(rasm-vector-pictures)
