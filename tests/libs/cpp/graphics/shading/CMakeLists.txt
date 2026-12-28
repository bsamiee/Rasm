project(rasm-shading-tests LANGUAGES C CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

set_source_files_properties(math.metal fields/noise.metal PROPERTIES LANGUAGE C SKIP_PRECOMPILE_HEADERS ON)
add_metal_suite(${PROJECT_NAME}-precise LIBRARIES rasm-parameters rasm-shading)
add_metal_suite(
    ${PROJECT_NAME}-fast
    LIBRARIES
    rasm-parameters
    rasm-shading
    OPTIONS
    -fmetal-math-fp32-functions=fast
)
foreach(tests IN ITEMS ${PROJECT_NAME}-precise ${PROJECT_NAME}-fast)
    target_sources(${tests} PRIVATE math.metal fields/noise.metal)
    target_compile_options(${tests} PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
endforeach()
