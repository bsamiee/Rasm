project(rasm-effects-tests LANGUAGES CXX OBJCXX)

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/shading/listing/listing.cmake")

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-effects rasm-imaging rasm-test-operations TIMEOUT 120)
target_presets(${PROJECT_NAME} graphics/effects/layers graphics/effects/sky graphics/effects/transitions)
test_package(rasm-effects)
