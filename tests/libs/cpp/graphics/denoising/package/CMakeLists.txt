if(NOT TARGET rasm-denoising)
    return()
endif()

project(rasm-denoising-package-tests LANGUAGES NONE)

# --- [TESTS] ----------------------------------------------------------------------------

rasm_test_package(rasm-denoising)
