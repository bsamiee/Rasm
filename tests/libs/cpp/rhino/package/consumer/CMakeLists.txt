cmake_minimum_required(VERSION 4.5)

project(rasm-rhino-consumer LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rasm-rhino REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

get_target_property(headers rasm-rhino::rasm-rhino HEADER_SET)
list(TRANSFORM headers REPLACE "^(.+)$" "#include \"\\1\"")
list(JOIN headers "\n" included)
enable_testing()
foreach(extension IN ITEMS c cpp)
    set(source "${CMAKE_CURRENT_BINARY_DIR}/consumer.${extension}")
    file(
        CONFIGURE
        OUTPUT "${source}"
        CONTENT
            "${included}\n\nint main() {\n    const rasm_rhino_uuid host = {};\n    rasm_rhino_session* session = nullptr;\n    return rasm_rhino_open(RASM_RHINO_INTERFACE_DIGEST, host, &session) == rasm_rhino_status_done;\n}\n"
        @ONLY
    )
    add_executable(consumer_${extension} "${source}")
    set_target_properties(
        consumer_${extension}
        PROPERTIES C_EXTENSIONS OFF CXX_STANDARD 26 CXX_STANDARD_REQUIRED ON CXX_EXTENSIONS OFF COMPILE_WARNING_AS_ERROR ON
    )
    target_link_libraries(consumer_${extension} PRIVATE rasm-rhino::rasm-rhino)
    add_test(NAME imports_${extension} COMMAND dyld_info -imports "$<TARGET_FILE:consumer_${extension}>")
    set_tests_properties(imports_${extension} PROPERTIES PASS_REGULAR_EXPRESSION "_rasm_rhino_open +\\(from librasm-rhino\\)")
endforeach()
