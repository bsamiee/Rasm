project(rasm-graphics-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-graphics rasm-test-operations)
test_package(rasm-graphics CLIENT client.c FRAMEWORKS Foundation Metal NEEDED CoreGraphics)
