if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-vector-raster-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

get_property(kernels TARGET rasm-vector-shaders PROPERTY SOURCE_SET_kernels)
set(library "${CMAKE_CURRENT_BINARY_DIR}/vector_raster.metallib")
rasm_test_metallib(rasm-vector-raster-tests-metallib "${library}" SOURCES vector_raster_probes.metal ${kernels} INCLUDE_TARGETS rasm-vector-shaders)
add_executable(rasm-vector-raster-tests vector_raster_test.mm)
target_sources(rasm-vector-raster-tests PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${library}")
target_compile_definitions(rasm-vector-raster-tests PRIVATE "RASM_TEST_METALLIB=\"${library}\"")
target_link_libraries(rasm-vector-raster-tests PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2-main)
add_dependencies(rasm-vector-raster-tests rasm-vector-raster-tests-metallib)
rasm_test(rasm-vector-raster-tests TIMEOUT 60 LOCK rasm_gpu)
