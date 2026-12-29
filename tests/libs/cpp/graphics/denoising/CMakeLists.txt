project(rasm-denoising-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-denoising rasm-test-operations OpenImageDenoise::OpenImageDenoise TIMEOUT 180)
set_property(TARGET ${PROJECT_NAME} PROPERTY BUILD_RPATH "$<TARGET_FILE_DIR:rasm-denoising>")
test_package(rasm-denoising CLIENT client.mm FRAMEWORKS Foundation Metal NEEDED CoreGraphics)
