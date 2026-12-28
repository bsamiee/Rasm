include_guard(GLOBAL)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(target_metal_sources target)
    find_program(script_shell bash HINTS ENV ProgramFiles ENV LOCALAPPDATA PATH_SUFFIXES Git/bin Programs/Git/bin REQUIRED)
    cmake_parse_arguments(PARSE_ARGN shader "" "" "SOURCES;FUNCTIONS;INCLUDES;DEFINITIONS;OPTIONS;DEPENDS")
    foreach(provider IN LISTS shader_FUNCTIONS)
        get_property(functions TARGET ${provider} PROPERTY SOURCE_SET_shader_functions)
        list(APPEND shader_SOURCES ${functions})
    endforeach()
    list(REMOVE_DUPLICATES shader_SOURCES)
    set(emulation "${CMAKE_CURRENT_FUNCTION_LIST_DIR}")
    list(TRANSFORM shader_INCLUDES PREPEND -I)
    list(TRANSFORM shader_DEFINITIONS PREPEND -D)
    set(architecture "")
    if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$")
        set(architecture "-march=x86-64-v3")
    endif()
    foreach(source IN LISTS shader_SOURCES)
        cmake_path(ABSOLUTE_PATH source NORMALIZE)
        cmake_path(RELATIVE_PATH source BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" OUTPUT_VARIABLE name)
        string(REPLACE "../" "_/" name "${name}")
        set(lowered "${CMAKE_CURRENT_BINARY_DIR}/${target}-shaders/${name}.ii")
        cmake_path(GET lowered PARENT_PATH folder)
        file(MAKE_DIRECTORY "${folder}")
        add_custom_command(
            OUTPUT "${lowered}"
            COMMAND
                "${CMAKE_COMMAND}" -E env "SHADER_COMPILER=${CMAKE_CXX_COMPILER}" "${script_shell}" "${emulation}/lower.sh" "${lowered}" "${source}" ${shader_INCLUDES} ${shader_DEFINITIONS}
                ${shader_OPTIONS} -MD -MF "${lowered}.d" -MQ "${lowered}"
            DEPENDS "${source}" "${emulation}/kernels.awk" "${emulation}/language.rsp" "${emulation}/lower.sed" "${emulation}/lower.sh" ${shader_DEPENDS}
            DEPFILE "${lowered}.d"
            VERBATIM
        )
        set_source_files_properties(
            "${lowered}"
            PROPERTIES
                LANGUAGE CXX
                SKIP_LINTING ON
                SKIP_PRECOMPILE_HEADERS ON
                OBJECT_DEPENDS "${emulation}/language.rsp"
                COMPILE_OPTIONS
                    "-xc++-cpp-output;@${emulation}/language.rsp;${architecture};$<$<CONFIG:Debug>:-O2>;-fno-sanitize=integer,implicit-conversion,float-divide-by-zero,float-cast-overflow,null,vptr;$<$<BOOL:${TOOLCHAIN_SANITIZERS}>:-fsanitize=integer-divide-by-zero>"
        )
        target_sources(${target} PRIVATE "${lowered}")
        set_property(TARGET ${target} APPEND PROPERTY LOWERED_SHADERS "${lowered}")
    endforeach()
    target_link_libraries(${target} PRIVATE rasm-emulation::rasm-emulation)
endfunction()

function(target_metal_host_sources target)
    foreach(source IN LISTS ARGN)
        cmake_path(ABSOLUTE_PATH source NORMALIZE)
        cmake_path(RELATIVE_PATH source BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" OUTPUT_VARIABLE name)
        string(REPLACE "../" "_/" name "${name}")
        set(unit "${CMAKE_CURRENT_BINARY_DIR}/${target}-shaders/${name}.cpp")
        file(CONFIGURE OUTPUT "${unit}" CONTENT "#include \"${source}\"\n")
        set_source_files_properties("${unit}" PROPERTIES SKIP_LINTING ON COMPILE_OPTIONS "-w")
        target_sources(${target} PRIVATE "${unit}")
    endforeach()
endfunction()
