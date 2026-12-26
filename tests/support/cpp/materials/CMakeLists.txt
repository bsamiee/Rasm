project(rasm-test-material LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-material STATIC appearance.cpp bakery.mm photograph.mm)
target_sources(rasm-test-material PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES appearance.hpp bakery.hpp photograph.hpp)
target_link_libraries(rasm-test-material PUBLIC rasm-material-shaders rasm-test-metal-compute)
target_compile_definitions(
    rasm-test-material
    PUBLIC "MATERIAL_SHADERS=\"$<TARGET_FILE_DIR:rasm-material-shaders>/rasm-material-shaders.metallib\"" "MATERIAL_REFERENCES=\"${CMAKE_CURRENT_SOURCE_DIR}/references.json\""
)
target_frameworks(rasm-test-material PRIVATE ImageIO)
add_dependencies(rasm-test-material rasm-material-shaders_metallib rasm-material-shaders_listing)

add_executable(material-sheet sheet.mm)
target_link_libraries(material-sheet PRIVATE rasm-test-material magic_enum::magic_enum)
