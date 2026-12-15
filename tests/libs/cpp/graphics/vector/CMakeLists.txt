if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-vector-raster-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-vector-raster-tests vector_raster_test.mm)
target_link_libraries(rasm-vector-raster-tests PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2-main)
get_property(kernels TARGET rasm-vector-shaders PROPERTY SOURCE_SET_kernels)
rasm_test_metallib(rasm-vector-raster-tests SOURCES vector_raster_probes.metal ${kernels} INCLUDE_TARGETS rasm-vector-shaders)
rasm_test(rasm-vector-raster-tests GPU TIMEOUT 60)
