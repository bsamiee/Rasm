if(NOT TARGET rasm-test-metal OR NOT TARGET rasm-effects-layouts)
    return()
endif()

project(rasm-imaging-shader-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(
    rasm-imaging-shader-tests
    analysis/keys_test.mm
    analysis/sorting_test.mm
    analysis/statistics_test.mm
    color/channels_test.mm
    color/composite_test.mm
    color/gamuts_test.mm
    color/grading_test.mm
    color/luts_test.mm
    color/overlays_test.mm
    color/tone_test.mm
    color/transfers_test.mm
    finish/drafting_test.mm
    finish/enhancement_test.mm
    finish/glitch_test.mm
    finish/reprojection_test.mm
    finish/television_test.mm
    finish/visibility_test.mm
    optics/bloom_test.mm
    optics/bokeh_depth_test.mm
    optics/bokeh_test.mm
    optics/convolution_test.mm
    optics/edges_test.mm
    optics/flares_test.mm
    optics/kuwahara_test.mm
    optics/outlines_test.mm
    present/present_test.mm
    procedural/atmosphere_test.mm
    procedural/cells_test.mm
    procedural/materials_test.mm
    procedural/particles_test.mm
    procedural/patterns_test.mm
)
target_sources(rasm-imaging-shader-tests PRIVATE FILE_SET HEADERS FILES image.hpp finish/surface.hpp)
target_link_libraries(
    rasm-imaging-shader-tests
    PRIVATE rasm-test-metal rasm-imaging-shaders rasm-effects-layouts rasm-shading magic_enum::magic_enum
)
target_metallib(rasm-imaging-shader-tests DEFINITION TEST_METALLIB INCLUDE_TARGETS rasm-imaging-shaders)
catch2_suite(rasm-imaging-shader-tests GPU TIMEOUT 60)
