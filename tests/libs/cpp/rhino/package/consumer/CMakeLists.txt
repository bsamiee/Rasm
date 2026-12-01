cmake_minimum_required(VERSION 4.5)

project(rasm-rhino-consumer LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rasm-rhino REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

get_target_property(include_directory rasm-rhino::rhino INTERFACE_INCLUDE_DIRECTORIES)
file(GLOB_RECURSE headers RELATIVE "${include_directory}" "${include_directory}/*.h")
list(TRANSFORM headers REPLACE "^(.+)$" "#include \"\\1\"")
list(JOIN headers "\n" included)
file(
    CONFIGURE
    OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/consumer.c"
    CONTENT "${included}\n\nint main(void) {\n    RasmRhinoSession* session = 0;\n    return rasm_rhino_open(RASM_RHINO_INTERFACE_DIGEST, (RasmRhinoUuid){0}, &session) == RasmRhinoStatusDone;\n}\n"
    @ONLY
)
add_executable(consumer "${CMAKE_CURRENT_BINARY_DIR}/consumer.c")
set_target_properties(
    consumer
    PROPERTIES C_STANDARD 17 C_STANDARD_REQUIRED ON C_EXTENSIONS OFF COMPILE_WARNING_AS_ERROR ON
)
target_link_libraries(consumer PRIVATE rasm-rhino::rhino)

# --- [TESTS] ----------------------------------------------------------------------------

enable_testing()
add_test(NAME imports COMMAND dyld_info -imports "$<TARGET_FILE:consumer>")
set_tests_properties(imports PROPERTIES PASS_REGULAR_EXPRESSION "_rasm_rhino_open +\\(from librasm-rhino\\)")
