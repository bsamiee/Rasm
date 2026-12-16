if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-vector-raster-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-vector-raster-tests vector_raster_test.mm)
target_link_libraries(rasm-vector-raster-tests PRIVATE rasm-vector-shaders rasm-test-metal)
get_property(kernels TARGET rasm-vector-shaders PROPERTY SOURCE_SET_kernels)
target_metallib(rasm-vector-raster-tests DEFINITION TEST_METALLIB SOURCES ${kernels} INCLUDE_TARGETS rasm-vector-shaders)
catch2_suite(rasm-vector-raster-tests GPU TIMEOUT 60)
