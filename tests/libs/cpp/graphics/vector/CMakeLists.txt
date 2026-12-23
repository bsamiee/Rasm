if(NOT TARGET rasm-test-metal OR NOT TARGET rasm-vector-shaders)
    return()
endif()

project(rasm-vector-raster-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-vector-raster-tests vector_raster_test.mm)
target_link_libraries(rasm-vector-raster-tests PRIVATE rasm-vector-shaders rasm-shading rasm-test-metal)
target_metallib(rasm-vector-raster-tests DEFINITION TEST_METALLIB INCLUDE_TARGETS rasm-vector-shaders)
catch2_suite(rasm-vector-raster-tests GPU TIMEOUT 60)
