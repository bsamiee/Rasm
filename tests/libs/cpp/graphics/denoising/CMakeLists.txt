if(NOT TARGET rasm-denoising OR NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-denoising-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-denoising-tests denoiser_test.mm metalfx_test.mm)
target_link_libraries(rasm-denoising-tests PRIVATE rasm-denoising rasm-test-metal OpenImageDenoise::OpenImageDenoise)
target_frameworks(rasm-denoising-tests PRIVATE Metal MetalFX Foundation)
catch2_suite(rasm-denoising-tests GPU TIMEOUT 180)
