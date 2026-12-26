project(rasm-test-msl LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_program(gnu_sed sed REQUIRED)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(target_metal_sources target)
    cmake_parse_arguments(PARSE_ARGN shader "" "" "SOURCES;INCLUDES;DEFINITIONS;DEPENDS")
    set(msl "${rasm-test-msl_SOURCE_DIR}")
    set(language
        -std=c++2d
        -D__METAL_VERSION__=410
        -DPARAMETERS
        -fdeclspec
        -w
    )
    list(TRANSFORM shader_INCLUDES PREPEND -I)
    list(TRANSFORM shader_DEFINITIONS PREPEND -D)
    foreach(source IN LISTS shader_SOURCES)
        cmake_path(ABSOLUTE_PATH source NORMALIZE)
        cmake_path(GET source STEM name)
        set(expanded "${CMAKE_CURRENT_BINARY_DIR}/${target}/${name}.i")
        set(lowered "${CMAKE_CURRENT_BINARY_DIR}/${target}/${name}.ii")
        cmake_path(GET expanded PARENT_PATH folder)
        file(MAKE_DIRECTORY "${folder}")
        add_custom_command(
            OUTPUT "${lowered}"
            BYPRODUCTS "${expanded}"
            COMMAND "${CMAKE_CXX_COMPILER}" -x c++ ${language} ${shader_DEFINITIONS} -isystem "${msl}" ${shader_INCLUDES} -MD -MF "${lowered}.d" -MQ "${lowered}" -E "${source}" -o "${expanded}"
            COMMAND "${gnu_sed}" -E -f "${msl}/lower.sed" "${expanded}" > "${lowered}"
            DEPENDS "${source}" "${msl}/lower.sed" ${shader_DEPENDS}
            DEPFILE "${lowered}.d"
            VERBATIM
        )
        set_source_files_properties(
            "${lowered}"
            PROPERTIES
                LANGUAGE CXX
                SKIP_LINTING ON
                COMPILE_OPTIONS
                    "-xc++-cpp-output;-fdeclspec;-fwrapv;-fno-finite-loops;-fno-strict-float-cast-overflow;-fno-sanitize=integer,implicit-conversion,float-divide-by-zero,float-cast-overflow,vptr;$<$<BOOL:${TOOLCHAIN_SANITIZERS}>:-fsanitize=integer-divide-by-zero>;-w"
        )
        target_sources(${target} PRIVATE "${lowered}")
    endforeach()
endfunction()
