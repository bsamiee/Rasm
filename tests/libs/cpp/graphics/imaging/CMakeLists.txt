if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-imaging-color-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

get_property(kernels TARGET rasm-imaging-shaders PROPERTY SOURCE_SET_kernels)
list(FILTER kernels INCLUDE REGEX "/(color/composite|analysis/(sorting|statistics)|optics/flares)\\.metal$")
set(probe_library "${CMAKE_CURRENT_BINARY_DIR}/color_pipeline.metallib")
rasm_test_metallib(rasm-imaging-color-metallib "${probe_library}" SOURCES color_pipeline_probes.metal ${kernels} INCLUDE_TARGETS rasm-imaging-shaders)
add_executable(rasm-imaging-color-tests color_pipeline_test.mm analysis_test.mm)
target_sources(rasm-imaging-color-tests PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${probe_library}")
target_compile_definitions(rasm-imaging-color-tests PRIVATE "RASM_TEST_METALLIB=\"${probe_library}\"")
target_link_libraries(rasm-imaging-color-tests PRIVATE rasm-test-metal rasm-test-catch2-main rasm-imaging-shaders magic_enum::magic_enum)
add_dependencies(rasm-imaging-color-tests rasm-imaging-color-metallib)
rasm_test(rasm-imaging-color-tests TIMEOUT 60 LOCK rasm_gpu)
