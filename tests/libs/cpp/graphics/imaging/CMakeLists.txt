project(rasm-imaging-tests LANGUAGES CXX OBJCXX)

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/shading/listing/listing.cmake")

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-imaging rasm-test-operations)
target_presets(
    ${PROJECT_NAME}
    graphics/imaging/analysis
    graphics/imaging/camera
    graphics/imaging/film
    graphics/imaging/print
    graphics/imaging/video
)
test_package(rasm-imaging)
