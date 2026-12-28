project(rasm-scheduling-queues-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-scheduling rasm-scheduling-abi rasm-test-operations)
test_package(rasm-graphics CLIENT client.c FRAMEWORKS Foundation Metal NEEDED CoreGraphics)
test_package(rasm-scheduling)
