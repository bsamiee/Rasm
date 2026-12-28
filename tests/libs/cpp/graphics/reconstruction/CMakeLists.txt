project(rasm-reconstruction-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-reconstruction rasm-reconstruction-frames)
test_package(rasm-reconstruction)
test_package(rasm-reconstruction-frames)
