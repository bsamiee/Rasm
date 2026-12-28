project(rasm-denoising-package-tests LANGUAGES NONE)

include("${CMAKE_SOURCE_DIR}/tests/support/cpp/package/package.cmake")

# --- [TESTS] ----------------------------------------------------------------------------

test_package(rasm-denoising)
