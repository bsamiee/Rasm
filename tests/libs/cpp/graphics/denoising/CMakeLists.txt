project(rasm-denoising-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-denoising OpenImageDenoise::OpenImageDenoise TIMEOUT 180)
target_frameworks(${PROJECT_NAME} PRIVATE MetalFX)
set_property(TARGET ${PROJECT_NAME} PROPERTY BUILD_RPATH "$<TARGET_FILE_DIR:rasm-denoising>")

# --- [PACKAGE]

test_package(rasm-denoising CLIENT client.mm FRAMEWORKS Foundation Metal NEEDED CoreGraphics)
