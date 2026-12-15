if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-shading-math-tests LANGUAGES C CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set_source_files_properties(shading_math_probes.metal PROPERTIES LANGUAGE C)
set(rasm-shading-math-tests_options "")
set(rasm-shading-math-relaxed-tests_options -fmetal-math-mode=relaxed -fmetal-math-fp32-functions=fast)
foreach(tests IN ITEMS rasm-shading-math-tests rasm-shading-math-relaxed-tests)
    add_executable(${tests} shading_math_test.mm shading_math_probes.metal)
    target_compile_options(${tests} PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
    target_link_libraries(${tests} PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2-main)
    rasm_test_metallib(${tests} SOURCES shading_math_probes.metal INCLUDE_TARGETS rasm-vector-shaders OPTIONS ${${tests}_options})
    rasm_test(${tests} GPU TIMEOUT 60)
endforeach()
