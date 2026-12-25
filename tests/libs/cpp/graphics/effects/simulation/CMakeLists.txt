project(rasm-simulation-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-simulation-tests simulation_test.mm)
target_link_libraries(rasm-simulation-tests PRIVATE rasm-simulation rasm-test-metal)
target_compile_definitions(rasm-simulation-tests PRIVATE "SIMULATION_SHADERS=\"$<TARGET_FILE_DIR:rasm-simulation>/rasm-simulation.metallib\"")
set_property(TARGET rasm-simulation-tests PROPERTY BUILD_RPATH "$<TARGET_FILE_DIR:rasm-simulation>")
target_frameworks(rasm-simulation-tests PRIVATE Metal Foundation)
add_dependencies(rasm-simulation-tests rasm-simulation_metallib)
catch2_suite(rasm-simulation-tests GPU TIMEOUT 120)
