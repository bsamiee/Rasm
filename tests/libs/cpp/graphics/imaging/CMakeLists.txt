if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-imaging-color-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-imaging-color-tests color_pipeline_test.mm analysis_test.mm)
target_link_libraries(rasm-imaging-color-tests PRIVATE rasm-test-metal rasm-test-catch2-main rasm-imaging-shaders magic_enum::magic_enum)
get_property(kernels TARGET rasm-imaging-shaders PROPERTY SOURCE_SET_kernels)
list(FILTER kernels INCLUDE REGEX "/(color/composite|analysis/sorting|optics/flares)\\.metal$")
rasm_test_metallib(rasm-imaging-color-tests SOURCES color_pipeline_probes.metal ${kernels} INCLUDE_TARGETS rasm-imaging-shaders)
rasm_test(rasm-imaging-color-tests GPU TIMEOUT 60)
