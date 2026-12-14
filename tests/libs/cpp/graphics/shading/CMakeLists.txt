if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-shading-math-tests LANGUAGES C CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set_source_files_properties(shading_math_probes.metal PROPERTIES LANGUAGE C)
set(rasm-shading-math-tests_options "")
set(rasm-shading-math-relaxed-tests_options -fmetal-math-mode=relaxed -fmetal-math-fp32-functions=fast)
foreach(tests IN ITEMS rasm-shading-math-tests rasm-shading-math-relaxed-tests)
    set(library "${CMAKE_CURRENT_BINARY_DIR}/${tests}.metallib")
    rasm_test_metallib(${tests}-metallib "${library}" SOURCES shading_math_probes.metal INCLUDE_TARGETS rasm-vector-shaders OPTIONS ${${tests}_options})
    add_executable(${tests} shading_math_test.mm shading_math_probes.metal)
    target_sources(${tests} PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${library}")
    target_compile_options(${tests} PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
    target_compile_definitions(${tests} PRIVATE "RASM_TEST_METALLIB=\"${library}\"")
    target_link_libraries(${tests} PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2-main)
    add_dependencies(${tests} ${tests}-metallib)
    rasm_test(${tests} GPU TIMEOUT 60)
endforeach()
