if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-imaging-color-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set(probe_library "${CMAKE_CURRENT_BINARY_DIR}/color_pipeline.metallib")
rasm_test_metallib(
    rasm-imaging-color-metallib
    "${probe_library}"
    SOURCES
        color_pipeline_probes.metal
        "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/imaging/color/composite.metal"
        "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/imaging/analysis/sorting.metal"
        "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/imaging/analysis/statistics.metal"
)
add_executable(rasm-imaging-color-tests color_pipeline_test.mm analysis_test.mm)
target_compile_definitions(rasm-imaging-color-tests PRIVATE "RASM_TEST_METALLIB=\"${probe_library}\"")
target_link_libraries(rasm-imaging-color-tests PRIVATE rasm-test-metal rasm-test-catch2-main rasm-imaging-shaders magic_enum::magic_enum)
add_dependencies(rasm-imaging-color-tests rasm-imaging-color-metallib)
rasm_test(rasm-imaging-color-tests TIMEOUT 60 LOCK rasm_gpu)
