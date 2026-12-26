project(rasm-shading-math-tests LANGUAGES C CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

set_source_files_properties(math.metal noise.metal PROPERTIES LANGUAGE C)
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
        medium_test.mm
        noise.metal
        noise_test.mm
        optics_test.mm
        perceptual_test.mm
        projections_test.mm
        sampling_test.mm
        sequences_test.mm
        surface_layers_test.mm
    )
    target_sources(${tests} PRIVATE FILE_SET HEADERS FILES dispatch.hpp)
    target_compile_options(${tests} PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
    target_link_libraries(${tests} PRIVATE rasm-shading rasm-vector-shaders rasm-test-metal magic_enum::magic_enum)
    target_metallib(${tests} SOURCES math.metal noise.metal surface_layers.metal INCLUDE_TARGETS rasm-vector-shaders OPTIONS ${${tests}_options})
    catch2_suite(${tests} GPU TIMEOUT 60 SPEC "~[native]")
    catch2_suite(${tests} GPU TIMEOUT 60 SPEC "[native]")
endforeach()
