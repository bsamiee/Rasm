project(rasm-effects-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-effects rasm-imaging rasm-test-operations TIMEOUT 600)
test_package(rasm-charts)
test_package(rasm-effects)
