project(rasm-test-materials LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-materials STATIC appearance.cpp bakery.mm photograph.mm)
set_source_files_properties(bakery.hpp PROPERTIES LANGUAGE OBJCXX)
target_sources(rasm-test-materials PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES appearance.hpp bakery.hpp photograph.hpp)
target_link_libraries(rasm-test-materials PUBLIC rasm-materials rasm-test-metal-compute)
target_compile_definitions(
    rasm-test-materials
    PRIVATE "MATERIAL_SHADERS=\"$<TARGET_FILE_DIR:rasm-materials>/rasm-materials.metallib\""
    PUBLIC "MATERIAL_REFERENCES=\"${CMAKE_CURRENT_SOURCE_DIR}/references.json\""
)
target_frameworks(rasm-test-materials PRIVATE ImageIO)

add_executable(material-sheet sheet.mm)
target_link_libraries(material-sheet PRIVATE rasm-test-materials magic_enum::magic_enum)
