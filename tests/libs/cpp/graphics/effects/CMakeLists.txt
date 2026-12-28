project(rasm-effects-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-effects rasm-imaging rasm-test-operations TIMEOUT 120)
target_presets(${PROJECT_NAME} graphics/effects/sky)
test_package(rasm-charts)
test_package(rasm-effects)
