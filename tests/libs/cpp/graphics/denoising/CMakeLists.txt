if(NOT TARGET rasm-denoising OR NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-denoising-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(${PROJECT_NAME} denoiser_test.mm metalfx_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-denoising rasm-test-metal OpenImageDenoise::OpenImageDenoise)
target_frameworks(${PROJECT_NAME} PRIVATE Metal MetalFX Foundation)
catch2_suite(${PROJECT_NAME} GPU TIMEOUT 180)
