project(rasm-imaging-shader-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(
    rasm-imaging-shader-tests
    analysis/optical_flow_test.mm
    analysis/overlays_test.mm
    analysis/pyramids_test.mm
    analysis/qualifiers_test.mm
    analysis/sorting_test.mm
    analysis/statistics_test.mm
    camera/bloom_test.mm
    camera/defocus_test.mm
    camera/flares_test.mm
    camera/point_spread_test.mm
    color/channels_test.mm
    color/composite_test.mm
    color/gamuts_test.mm
    color/grading_test.mm
    color/luts_test.mm
    color/tone_test.mm
    color/transfers_test.mm
    depth/reprojection_test.mm
    depth/visibility_test.mm
    filters/cleaning_test.mm
    filters/convolution_test.mm
    filters/edges_test.mm
    filters/local_tone_test.mm
    filters/morphology_test.mm
    filters/neural_network_test.mm
    filters/outlines_test.mm
    painting/kuwahara_test.mm
    presentation_test.mm
    print/drafting_test.mm
    procedural/atmosphere_test.mm
    procedural/cells_test.mm
    procedural/particles_test.mm
    procedural/patterns_test.mm
    relief/conversion_test.mm
    relief/exposure_test.mm
    relief/profiles_test.mm
    relief/regions_test.mm
    relief/transport_test.mm
    relief/weathering_test.mm
    video/codecs_test.mm
    video/displays_test.mm
    video/glitch_test.mm
    video/signals_test.mm
)
target_sources(rasm-imaging-shader-tests PRIVATE FILE_SET HEADERS FILES depth/surface.hpp relief/passes.hpp)
target_link_libraries(rasm-imaging-shader-tests PRIVATE rasm-test-metal rasm-imaging-shaders rasm-shading magic_enum::magic_enum)
set(precompiled_headers
    Metal/MTLPixelFormat.h
    Metal/MTLTexture.h
    Metal/MTLTypes.h
    catch2/catch_test_macros.hpp
    catch2/generators/catch_generators.hpp
    catch2/matchers/catch_matchers_range_equals.hpp
    algorithm
    array
    bit
    cmath
    concepts
    cstddef
    cstdint
    expected
    format
    functional
    initializer_list
    optional
    ranges
    source_location
    span
    string
    utility
    variant
    vector
)
list(TRANSFORM precompiled_headers REPLACE "^(.+)$" "$<$<COMPILE_LANGUAGE:OBJCXX>:<\\1$<ANGLE-R>>")
target_precompile_headers(rasm-imaging-shader-tests PRIVATE ${precompiled_headers})
target_metallib(rasm-imaging-shader-tests INCLUDE_TARGETS rasm-imaging-shaders)
catch2_suite(rasm-imaging-shader-tests GPU TIMEOUT 60 SPEC "~[native]")
catch2_suite(rasm-imaging-shader-tests GPU TIMEOUT 60 SPEC "[native]")
