project(rasm-test-materials LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-materials STATIC appearance.cpp library.mm photograph.mm references.cpp)
set_source_files_properties(library.hxx PROPERTIES LANGUAGE OBJCXX)
target_sources(
    rasm-test-materials
    PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES answers.hxx appearance.hxx library.hxx photograph.hxx references.hxx
)
target_link_libraries(rasm-test-materials PUBLIC rasm-materials rasm-outcomes rasm-test-metal-compute PRIVATE glaze::glaze)
target_compile_definitions(
    rasm-test-materials
    PUBLIC "MATERIAL_REFERENCES=\"${CMAKE_CURRENT_SOURCE_DIR}/references.json\""
    PRIVATE "MATERIAL_SHADERS=\"$<TARGET_FILE_DIR:rasm-materials>/rasm-materials.metallib\""
)
target_frameworks(rasm-test-materials PRIVATE Accelerate ImageIO)

add_test_executable(material-comparison comparison.mm)
target_link_libraries(material-comparison PRIVATE rasm-outcomes rasm-test-materials magic_enum::magic_enum)

add_test_executable(material-stand stand.mm)
target_link_libraries(material-stand PRIVATE rasm-outcomes rasm-test-materials)
target_frameworks(material-stand PRIVATE Foundation ImageIO Metal)
