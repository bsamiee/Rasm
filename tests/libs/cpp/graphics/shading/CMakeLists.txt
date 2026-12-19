if(NOT TARGET rasm-test-metal OR NOT TARGET rasm-vector-shaders)
    return()
endif()

project(rasm-shading-math-tests LANGUAGES C CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set_source_files_properties(math.metal PROPERTIES LANGUAGE C)
set(rasm-shading-math-tests_options "")
set(rasm-shading-math-fast-tests_options -fmetal-math-fp32-functions=fast)
foreach(tests IN ITEMS rasm-shading-math-tests rasm-shading-math-fast-tests)
    add_executable(
        ${tests}
        ../vector/bezier_test.mm
        aperture_test.mm
        blend_test.mm
        fields_test.mm
        hash_test.mm
        math.metal
        noise_test.mm
        optics_test.mm
        perceptual_test.mm
        projections_test.mm
        sampling_test.mm
    )
    target_sources(${tests} PRIVATE FILE_SET HEADERS FILES dispatch.hpp)
    target_compile_options(${tests} PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
    target_link_libraries(${tests} PRIVATE rasm-shading rasm-vector-shaders rasm-test-metal)
    target_metallib(${tests} DEFINITION TEST_METALLIB SOURCES math.metal INCLUDE_TARGETS rasm-vector-shaders OPTIONS ${${tests}_options})
    catch2_suite(${tests} GPU TIMEOUT 60)
endforeach()
