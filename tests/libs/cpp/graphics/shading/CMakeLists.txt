if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-shading-math-tests LANGUAGES C CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set(library "${CMAKE_CURRENT_BINARY_DIR}/shading_math.metallib")
rasm_test_metallib(rasm-shading-math-tests-metallib "${library}" SOURCES shading_math_probes.metal INCLUDE_TARGETS rasm-vector-shaders)
set_source_files_properties(shading_math_probes.metal PROPERTIES LANGUAGE C)
add_executable(rasm-shading-math-tests shading_math_test.mm shading_math_probes.metal)
target_sources(rasm-shading-math-tests PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${library}")
target_compile_options(rasm-shading-math-tests PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
target_compile_definitions(rasm-shading-math-tests PRIVATE "RASM_TEST_METALLIB=\"${library}\"")
target_link_libraries(rasm-shading-math-tests PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2-main)
add_dependencies(rasm-shading-math-tests rasm-shading-math-tests-metallib)
rasm_test(rasm-shading-math-tests TIMEOUT 60 LOCK rasm_gpu)
