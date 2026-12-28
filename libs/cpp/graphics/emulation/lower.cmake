include_guard(GLOBAL)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(target_metal_sources target)
    cmake_parse_arguments(PARSE_ARGN shader "" "" "SOURCES;INCLUDES;DEFINITIONS;DEPENDS")
    set(emulation "${CMAKE_CURRENT_FUNCTION_LIST_DIR}")
    set(folder "${CMAKE_CURRENT_BINARY_DIR}/${target}")
    file(MAKE_DIRECTORY "${folder}")
    list(TRANSFORM shader_INCLUDES PREPEND -I)
    list(TRANSFORM shader_DEFINITIONS PREPEND -D)
    foreach(source IN LISTS shader_SOURCES)
        cmake_path(ABSOLUTE_PATH source NORMALIZE)
        cmake_path(GET source STEM name)
        set(lowered "${folder}/${name}.ii")
        add_custom_command(
            OUTPUT "${lowered}"
            COMMAND
                "${CMAKE_COMMAND}" -E env "CXX=${CMAKE_CXX_COMPILER}" "${emulation}/lower.sh" "${lowered}" "${source}" ${shader_INCLUDES} ${shader_DEFINITIONS} -MD -MF "${lowered}.d" -MQ "${lowered}"
            DEPENDS "${source}" "${emulation}/language.rsp" "${emulation}/lower.sed" "${emulation}/lower.sh" ${shader_DEPENDS}
            DEPFILE "${lowered}.d"
            VERBATIM
        )
        set_source_files_properties(
            "${lowered}"
            PROPERTIES
                LANGUAGE CXX
                SKIP_LINTING ON
                OBJECT_DEPENDS "${emulation}/language.rsp"
                COMPILE_OPTIONS
                    "-xc++-cpp-output;@${emulation}/language.rsp;-fno-sanitize=integer,implicit-conversion,float-divide-by-zero,float-cast-overflow,vptr;$<$<BOOL:${TOOLCHAIN_SANITIZERS}>:-fsanitize=integer-divide-by-zero>"
        )
        target_sources(${target} PRIVATE "${lowered}")
    endforeach()
    target_link_libraries(${target} PRIVATE rasm-emulation)
endfunction()
