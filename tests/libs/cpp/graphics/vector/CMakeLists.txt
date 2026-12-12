if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-vector-raster-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set(library "${CMAKE_CURRENT_BINARY_DIR}/vector_raster.metallib")
rasm_test_metallib(rasm-vector-raster-tests-metallib "${library}" SOURCES vector_raster_probes.metal "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/vector/winding.metal")
add_executable(rasm-vector-raster-tests vector_raster_test.mm)
target_compile_definitions(rasm-vector-raster-tests PRIVATE "RASM_TEST_METALLIB=\"${library}\"")
target_link_libraries(rasm-vector-raster-tests PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2-main)
add_dependencies(rasm-vector-raster-tests rasm-vector-raster-tests-metallib)
rasm_test(rasm-vector-raster-tests TIMEOUT 60 LOCK rasm_gpu)
