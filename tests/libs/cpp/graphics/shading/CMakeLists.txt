project(rasm-shading-tests LANGUAGES C CXX OBJCXX)

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/shading/listing/listing.cmake")

# --- [TESTS] ----------------------------------------------------------------------------

set_source_files_properties(math.metal fields/noise.metal PROPERTIES LANGUAGE C SKIP_PRECOMPILE_HEADERS ON)
foreach(functions IN ITEMS precise fast)
    set(tests ${PROJECT_NAME}-${functions})
    add_metal_suite(${tests} LIBRARIES rasm-shading OPTIONS -fmetal-math-fp32-functions=${functions})
    target_presets(${tests} graphics/shading)
    target_sources(${tests} PRIVATE math.metal fields/noise.metal)
    target_compile_options(${tests} PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
endforeach()
test_package(rasm-shading)
