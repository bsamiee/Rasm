project(rasm-vector-raster-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-vector-raster-tests vector_raster_test.mm)
target_link_libraries(rasm-vector-raster-tests PRIVATE rasm-vector-shaders rasm-shading rasm-test-metal)
target_metallib(rasm-vector-raster-tests INCLUDE_TARGETS rasm-vector-shaders)
catch2_suite(rasm-vector-raster-tests GPU TIMEOUT 60)

add_executable(rasm-vector-pictures-tests pictures_test.mm)
target_link_libraries(rasm-vector-pictures-tests PRIVATE rasm-vector-pictures rasm-test-metal)
target_compile_definitions(rasm-vector-pictures-tests PRIVATE "VECTOR_SHADERS=\"$<TARGET_FILE_DIR:rasm-vector-pictures>/rasm-vector-pictures.metallib\"")
add_dependencies(rasm-vector-pictures-tests rasm-vector-pictures_metallib)
catch2_suite(rasm-vector-pictures-tests GPU TIMEOUT 60)
