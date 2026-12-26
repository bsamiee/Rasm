project(rasm-effects-layouts-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-effects-layouts-tests environment/volumes_test.mm particles/populations_test.mm)
target_link_libraries(rasm-effects-layouts-tests PRIVATE rasm-effects-layouts rasm-shading rasm-test-metal)
target_metallib(rasm-effects-layouts-tests INCLUDE_TARGETS rasm-effects-layouts rasm-imaging-shaders)
catch2_suite(rasm-effects-layouts-tests GPU TIMEOUT 60 SPEC "~[native]")
catch2_suite(rasm-effects-layouts-tests GPU TIMEOUT 120 SPEC "[native]")
