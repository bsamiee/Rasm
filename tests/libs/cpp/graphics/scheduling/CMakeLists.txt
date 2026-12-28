project(rasm-scheduling-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-scheduling rasm-scheduling-abi)
test_package(rasm-scheduling)
