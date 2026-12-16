if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-imaging-shader-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(
    rasm-imaging-shader-tests
    analysis/sorting_test.mm
    analysis/statistics_test.mm
    color/channels_test.mm
    color/composite_test.mm
    color/gamuts_test.mm
    color/overlays_test.mm
    color/transfers_test.mm
    finish/glitch_test.mm
    finish/television_test.mm
    optics/bokeh_depth_test.mm
    optics/bokeh_test.mm
    optics/edges_test.mm
    optics/flares_test.mm
    optics/kuwahara_test.mm
    optics/outlines_test.mm
    present/present_test.mm
    procedural/atmosphere_test.mm
)
target_link_libraries(rasm-imaging-shader-tests PRIVATE rasm-test-metal rasm-imaging-shaders magic_enum::magic_enum)
get_property(kernels TARGET rasm-imaging-shaders PROPERTY SOURCE_SET_kernels)
target_metallib(rasm-imaging-shader-tests DEFINITION TEST_METALLIB SOURCES ${kernels} INCLUDE_TARGETS rasm-imaging-shaders)
catch2_suite(rasm-imaging-shader-tests GPU TIMEOUT 60)
