if(NOT TARGET rasm-test-metal OR NOT TARGET rasm-effects-layouts)
    return()
endif()

project(rasm-effects-layouts-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-effects-layouts-tests materials/bake_test.mm)
target_link_libraries(rasm-effects-layouts-tests PRIVATE rasm-effects-layouts rasm-shading rasm-test-metal)
target_metallib(rasm-effects-layouts-tests DEFINITION TEST_METALLIB INCLUDE_TARGETS rasm-effects-layouts rasm-imaging-shaders)
catch2_suite(rasm-effects-layouts-tests GPU TIMEOUT 60)
