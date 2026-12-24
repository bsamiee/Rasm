# --- [SYMBOLS] --------------------------------------------------------------------------

if(CMAKE_SCRIPT_MODE_FILE)
    cmake_minimum_required(VERSION 4.5)

    # --- [DECLARATIONS]

    file(READ "${graph}" api)
    string(JSON symbols ARRAY_SPLIT "${api}" symbols)
    set(functions "")
    foreach(symbol IN LISTS symbols)
        string(JSON kind GET "${symbol}" kind identifier)
        if(NOT kind STREQUAL "c.func")
            continue()
        endif()
        string(JSON uri GET "${symbol}" location uri)
        string(REGEX REPLACE "^file://(localhost)?/" "/" location "${uri}")
        string(REGEX MATCHALL "%[0-9A-Fa-f][0-9A-Fa-f]" escapes "${location}")
        list(REMOVE_DUPLICATES escapes)
        list(REMOVE_ITEM escapes "%25" "%00")
        foreach(escape IN LISTS escapes)
            string(SUBSTRING "${escape}" 1 2 hex)
            math(EXPR byte "0x${hex}")
            string(ASCII ${byte} decoded)
            string(REPLACE "${escape}" "${decoded}" location "${location}")
        endforeach()
        string(REPLACE "%25" "%" location "${location}")
        string(REGEX REPLACE "^/([A-Za-z]:/)" "\\1" location "${location}")
        cmake_path(NORMAL_PATH location)
        string(JSON usr GET "${symbol}" identifier precise)
        if(location IN_LIST headers AND usr MATCHES "^c:@F@")
            string(JSON name GET "${symbol}" names title)
            if(name IN_LIST functions)
                message(FATAL_ERROR "Duplicate exported function ${name} in ${graph}")
            endif()
            list(APPEND functions "${name}")
        endif()
    endforeach()
    if(NOT functions)
        message(FATAL_ERROR "No external C functions in the public headers for ${exports}")
    endif()
    list(SORT functions)

    # --- [EXPORT_LIST]

    if(macho)
        list(TRANSFORM functions PREPEND _)
        list(JOIN functions "\n" listed)
    else()
        list(JOIN functions "; " listed)
        set(listed "{ global: ${listed}; local: *; };")
    endif()
    file(CONFIGURE OUTPUT "${exports}" CONTENT "${listed}\n" @ONLY)
    return()
endif()

# --- [LANGUAGE_MODES] -------------------------------------------------------------------

foreach(language IN ITEMS C OBJC)
    if(CMAKE_${language}_COMPILER_VERSION VERSION_GREATER_EQUAL 19)
        set(CMAKE_${language}23_STANDARD_COMPILE_OPTION -std=c2y)
    endif()
    if(CMAKE_${language}XX_COMPILER_VERSION VERSION_GREATER_EQUAL 23)
        set(CMAKE_${language}XX26_STANDARD_COMPILE_OPTION -std=c++2d)
    endif()
endforeach()

# --- [OUTPUTS] --------------------------------------------------------------------------

foreach(kind IN ITEMS ARCHIVE LIBRARY RUNTIME)
    if(DEFINED CACHE{CMAKE_${kind}_OUTPUT_DIRECTORY})
        set(CMAKE_${kind}_OUTPUT_DIRECTORY "$CACHE{CMAKE_${kind}_OUTPUT_DIRECTORY}/${PROJECT_NAME}")
    endif()
endforeach()

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FRAMEWORKS]

function(target_frameworks target scope)
    cmake_parse_arguments(PARSE_ARGV 2 link "" "" "NEEDED")
    foreach(framework IN LISTS link_UNPARSED_ARGUMENTS link_NEEDED)
        find_library(${framework}_framework ${framework} NO_CACHE REQUIRED)
        set(feature FRAMEWORK)
        if(framework IN_LIST link_NEEDED)
            set(feature NEEDED_FRAMEWORK)
        endif()
        target_link_libraries(${target} ${scope} "$<BUILD_INTERFACE:$<LINK_LIBRARY:${feature},${${framework}_framework}>>" "$<INSTALL_INTERFACE:$<LINK_LIBRARY:${feature},${framework}>>")
    endforeach()
endfunction()

# --- [MEMBERS]

function(set_member_options)
    cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)

    # --- [COMPILATION]

    set(compile
        -Weverything
        -Wno-c++98-compat-pedantic
        -Wno-c23-extensions
        -Wno-nullability-extension
        -Wno-objc-missing-property-synthesis
        -Wno-padded
        -Wno-pre-c11-compat
        -Wno-pre-c23-compat
        -Wno-selector-type-mismatch
        -Wno-switch-default
        "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,23>>:-Wno-lifetime-safety-lifetimebound-violation>"
        -ferror-limit=0
        "$<$<AND:$<BOOL:${TOOLCHAIN_SANITIZERS}>,$<PLATFORM_ID:Darwin>>:-O0>"
        "$<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fobjc-arc>"
    )

    # --- [LINKING]

    set(link "$<$<LINK_LANGUAGE:OBJC,OBJCXX>:-fobjc-link-runtime>")
    set(lto_cache "")
    if(DEFINED TOOLCHAIN_LTO_CACHE_DIR AND TOOLCHAIN_LTO_CACHE_DIR AND NOT TOOLCHAIN_SANITIZERS)
        if(APPLE AND NOT CMAKE_LINKER_TYPE STREQUAL "LLD")
            set(lto_cache
                "LINKER:-cache_path_lto,${TOOLCHAIN_LTO_CACHE_DIR}"
                "LINKER:-prune_after_lto,${TOOLCHAIN_LTO_CACHE_EXPIRATION}"
                "LINKER:-max_relative_cache_size_lto,${TOOLCHAIN_LTO_CACHE_PERCENT}"
            )
        else()
            set(policy "prune_after=${TOOLCHAIN_LTO_CACHE_EXPIRATION}s:cache_size_bytes=${TOOLCHAIN_LTO_CACHE_BYTES}")
            if(WIN32)
                set(lto_cache "LINKER:/lldltocache:${TOOLCHAIN_LTO_CACHE_DIR}" "LINKER:/lldltocachepolicy:${policy}")
            elseif(APPLE)
                set(lto_cache "LINKER:-cache_path_lto,${TOOLCHAIN_LTO_CACHE_DIR}" "LINKER:--thinlto-cache-policy=${policy}")
            else()
                set(lto_cache "LINKER:--thinlto-cache-dir=${TOOLCHAIN_LTO_CACHE_DIR}" "LINKER:--thinlto-cache-policy=${policy}")
            endif()
        endif()
    endif()

    # --- [TOOLS]

    set(header_mode "$<$<COMPILE_LANGUAGE:C>:-xc-header>" "$<$<COMPILE_LANGUAGE:CXX>:-xc++-header>" "$<$<COMPILE_LANGUAGE:OBJCXX>:-xobjective-c++-header>" "SHELL:-Xclang -emit-obj")
    set(dsymutil "")
    if(DEFINED CMAKE_CXX_CLANG_TIDY AND CMAKE_CXX_CLANG_TIDY)
        find_program(tidy NAMES clang-tidy NO_CACHE REQUIRED)
        file(REAL_PATH "${tidy}" tidy)
        string(REPLACE ";--config-file;" ";--config-file=" configuration "${CMAKE_CXX_CLANG_TIDY}")
        list(FILTER configuration INCLUDE REGEX "^--config-file=")
        list(TRANSFORM configuration REPLACE "^--config-file=" "")
    elseif(APPLE AND (CMAKE_CONFIGURATION_TYPES OR (DEFINED CMAKE_BUILD_TYPE AND CMAKE_BUILD_TYPE MATCHES "^(Release|RelWithDebInfo)$")))
        execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=dsymutil OUTPUT_VARIABLE dsymutil OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    endif()

    # --- [TARGETS]

    get_directory_property(targets BUILDSYSTEM_TARGETS)
    set(objects "")
    set(packaged "")
    foreach(target IN LISTS targets)
        get_property(stated TARGET ${target} PROPERTY COMPILE_OPTIONS)
        set_property(TARGET ${target} PROPERTY COMPILE_OPTIONS ${compile} ${stated})
        get_property(stated TARGET ${target} PROPERTY LINK_OPTIONS)
        set_property(TARGET ${target} PROPERTY LINK_OPTIONS ${link} ${stated})
        get_property(type TARGET ${target} PROPERTY TYPE)
        get_property(exported TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        if(HEADERS IN_LIST exported OR msl_headers IN_LIST exported)
            get_property(layouts TARGET ${target} PROPERTY HEADER_DIRS)
            get_property(shaders TARGET ${target} PROPERTY HEADER_DIRS_msl_headers)
            set_property(TARGET ${target} APPEND PROPERTY TRANSITIVE_COMPILE_PROPERTIES METAL_INCLUDE_DIRECTORIES)
            set_property(TARGET ${target} PROPERTY INTERFACE_METAL_INCLUDE_DIRECTORIES ${layouts} ${shaders})
        endif()
        if(type STREQUAL OBJECT_LIBRARY)
            list(APPEND objects ${target})
        endif()
        if(PROJECT_VERSION AND HEADERS IN_LIST exported AND type MATCHES "^(INTERFACE|STATIC|SHARED)_LIBRARY$")
            list(APPEND packaged ${target})
        endif()
        if(type STREQUAL SHARED_LIBRARY)
            set(exposed ${target})
            set(pending ${target})
            while(pending)
                list(POP_FRONT pending holder)
                get_property(linked TARGET ${holder} PROPERTY LINK_LIBRARIES)
                list(TRANSFORM linked REPLACE "^\\$<BUILD_(LOCAL_)?INTERFACE:(.+)>$" "\\2")
                foreach(item IN LISTS linked)
                    if(TARGET ${item} AND NOT item IN_LIST exposed)
                        get_property(kind TARGET ${item} PROPERTY TYPE)
                        if(kind STREQUAL OBJECT_LIBRARY)
                            list(APPEND exposed ${item})
                            list(APPEND pending ${item})
                        endif()
                    endif()
                endforeach()
            endwhile()
            set_target_properties(
                ${exposed}
                PROPERTIES C_VISIBILITY_PRESET default CXX_VISIBILITY_PRESET default OBJC_VISIBILITY_PRESET default OBJCXX_VISIBILITY_PRESET default
            )
        endif()
        if(lto_cache AND type MATCHES "^(EXECUTABLE|SHARED_LIBRARY|MODULE_LIBRARY)$")
            target_link_options(${target} PRIVATE "$<$<CONFIG:Release>:${lto_cache}>")
        endif()
        if(dsymutil AND type STREQUAL SHARED_LIBRARY)
            target_link_options(${target} PRIVATE "$<$<CONFIG:Release>:LINKER:-object_path_lto,${CMAKE_CURRENT_BINARY_DIR}/CMakeFiles/${target}.dir/lto>")
            add_custom_command(
                TARGET ${target}
                POST_BUILD
                COMMAND
                    "$<$<CONFIG:Release,RelWithDebInfo>:${CMAKE_COMMAND}>" "$<$<CONFIG:Release,RelWithDebInfo>:-E>" "$<$<CONFIG:Release,RelWithDebInfo>:rm>" "$<$<CONFIG:Release,RelWithDebInfo>:-rf>"
                    "$<$<CONFIG:Release,RelWithDebInfo>:$<TARGET_FILE:${target}>.dSYM>"
                COMMAND "$<$<CONFIG:Release,RelWithDebInfo>:${dsymutil}>" "$<$<CONFIG:Release,RelWithDebInfo>:$<TARGET_FILE:${target}>>"
                VERBATIM
            )
            set_property(TARGET ${target} APPEND PROPERTY ADDITIONAL_CLEAN_FILES "$<TARGET_FILE:${target}>.dSYM")
        endif()
        if(NOT tidy)
            continue()
        endif()
        get_property(sources TARGET ${target} PROPERTY SOURCES)
        if(NOT sources AND NOT type STREQUAL INTERFACE_LIBRARY)
            continue()
        endif()
        set(native CXX)
        foreach(source IN LISTS sources)
            get_property(language SOURCE "${source}" PROPERTY LANGUAGE)
            if(language STREQUAL OBJCXX)
                set(native OBJCXX)
                break()
            endif()
        endforeach()
        set(unit ${target})
        list(REMOVE_ITEM exported msl_headers clang_module)
        if(exported AND type STREQUAL INTERFACE_LIBRARY)
            set(unit ${target}_headers)
            add_library(${unit} OBJECT)
            target_link_libraries(${unit} PRIVATE ${target})
            set_property(TARGET ${unit} PROPERTY COMPILE_OPTIONS ${compile})
            set_property(TARGET ${unit} PROPERTY LINK_OPTIONS ${link})
            set_property(TARGET ${unit} PROPERTY DISABLE_PRECOMPILE_HEADERS ON)
            set_target_properties(
                ${unit}
                PROPERTIES C_COMPILER_LAUNCHER "" CXX_COMPILER_LAUNCHER "" OBJC_COMPILER_LAUNCHER "" OBJCXX_COMPILER_LAUNCHER ""
            )
        endif()
        get_property(sets TARGET ${target} PROPERTY HEADER_SETS)
        list(APPEND sets ${exported})
        list(REMOVE_DUPLICATES sets)
        list(REMOVE_ITEM sets msl_headers clang_module)
        foreach(set IN LISTS sets)
            get_property(headers TARGET ${target} PROPERTY HEADER_SET_${set})
            get_property(bases TARGET ${target} PROPERTY HEADER_DIRS_${set})
            set(declared ${headers})
            set(headers "")
            foreach(header IN LISTS declared)
                cmake_path(ABSOLUTE_PATH header BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE OUTPUT_VARIABLE path)
                cmake_path(IS_PREFIX CMAKE_CURRENT_SOURCE_DIR "${path}" owned)
                if(NOT owned)
                    continue()
                endif()
                list(APPEND headers "${header}")
                get_property(stated SOURCE "${header}" PROPERTY LANGUAGE)
                cmake_path(GET header EXTENSION LAST_ONLY header_extension)
                if(stated)
                    continue()
                elseif(header_extension STREQUAL ".h")
                    set_property(SOURCE "${header}" PROPERTY LANGUAGE C)
                else()
                    set_property(SOURCE "${header}" PROPERTY LANGUAGE ${native})
                endif()
            endforeach()
            if(NOT headers)
                continue()
            endif()
            target_sources(${unit} PRIVATE FILE_SET units_${set} TYPE SOURCES BASE_DIRS ${bases} FILES ${headers})
            set_property(FILE_SET units_${set} TARGET ${unit} PROPERTY COMPILE_OPTIONS ${header_mode})
            list(APPEND sources ${headers})
        endforeach()
        set_property(SOURCE ${sources} APPEND PROPERTY OBJECT_DEPENDS "${tidy}" ${configuration})
    endforeach()
    if(NOT packaged)
        return()
    endif()

    # --- [INTERFACE]

    include(GNUInstallDirs)
    set(shared_abi FALSE)
    set(version_options ARCH_INDEPENDENT)
    foreach(target IN LISTS packaged)
        get_property(type TARGET ${target} PROPERTY TYPE)
        if(type STREQUAL SHARED_LIBRARY)
            get_property(declared TARGET ${target} PROPERTY HEADER_SET)
            get_property(bases TARGET ${target} PROPERTY HEADER_DIRS)
            set(interface "")
            foreach(header IN LISTS declared)
                cmake_path(NORMAL_PATH header)
                list(APPEND interface "${header}")
            endforeach()
            list(GET bases 0 base)
            cmake_path(ABSOLUTE_PATH base BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE)
            cmake_path(RELATIVE_PATH CMAKE_CURRENT_SOURCE_DIR BASE_DIRECTORY "${base}" OUTPUT_VARIABLE folder)
            set(generated "${CMAKE_CURRENT_BINARY_DIR}/interface")
            set(digest_header "${generated}/${folder}/interface_digest.h")
            set(digest_script "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/digest.cmake")
            set(sidecar "${CMAKE_CURRENT_BINARY_DIR}/${target}.digest")
            string(REGEX REPLACE "^[^-]+-" "" library "${target}")
            string(MAKE_C_IDENTIFIER "${library}_interface_digest" constant)
            add_custom_command(
                OUTPUT "${digest_header}" "${sidecar}"
                COMMAND
                    "${CMAKE_COMMAND}" "-Dinterface_root=${bases}" "-Dinterface_headers=${interface}" "-Dinterface_output=${digest_header};${sidecar}"
                    "-Dinterface_content=#pragma once\\n\\nconstexpr unsigned long long ${constant} = 0x@digest@\\;;@digest@" -P "${digest_script}"
                DEPENDS ${interface} "${digest_script}"
                VERBATIM
            )
            target_sources(${target} PUBLIC FILE_SET interface_digest TYPE HEADERS BASE_DIRS "${generated}" FILES "${digest_header}")
            add_custom_target(${target}_digest DEPENDS "${digest_header}")
            foreach(object IN LISTS objects)
                target_include_directories(${object} PRIVATE "${generated}")
                add_dependencies(${object} ${target}_digest)
            endforeach()
        endif()
        get_property(headers TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        get_property(sources TARGET ${target} PROPERTY INTERFACE_SOURCE_SETS)
        if(clang_module IN_LIST headers)
            get_property(maps TARGET ${target} PROPERTY HEADER_SET_clang_module)
            get_property(base TARGET ${target} PROPERTY HEADER_DIRS_clang_module)
            cmake_path(NORMAL_PATH base)
            list(FILTER maps INCLUDE REGEX "\\.modulemap$")
            foreach(map IN LISTS maps)
                cmake_path(GET map PARENT_PATH directory)
                cmake_path(RELATIVE_PATH directory BASE_DIRECTORY "${base}" OUTPUT_VARIABLE relative)
                target_include_directories(${target} INTERFACE "$<BUILD_INTERFACE:$<$<COMPILE_LANGUAGE:Swift>:${directory}>>" "$<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}/${relative}>")
            endforeach()
        endif()
        set(files "")
        foreach(set IN LISTS headers)
            list(APPEND files FILE_SET ${set})
        endforeach()
        foreach(set IN LISTS sources)
            list(APPEND files FILE_SET ${set} DESTINATION "${CMAKE_INSTALL_INCLUDEDIR}")
        endforeach()
        if(NOT type STREQUAL INTERFACE_LIBRARY)
            set(version_options "")
        endif()
        if(NOT type STREQUAL SHARED_LIBRARY)
            install(TARGETS ${target} EXPORT ${PROJECT_NAME} COMPONENT Development ${files})
            continue()
        endif()
        set(shared_abi TRUE)
        install(TARGETS ${target} EXPORT ${PROJECT_NAME} ${files})
        set_target_properties(${target} PROPERTIES MACHO_COMPATIBILITY_VERSION "${PROJECT_VERSION}" MACHO_CURRENT_VERSION "${PROJECT_VERSION}")
        add_custom_command(
            TARGET ${target}
            POST_BUILD
            COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${sidecar}" "$<TARGET_FILE:${target}>.digest"
            VERBATIM
        )
        target_compile_features(${target} PUBLIC c_std_${CMAKE_C_STANDARD})
        if(NOT tidy)
            set_source_files_properties(${interface} PROPERTIES LANGUAGE C SKIP_PRECOMPILE_HEADERS ON)
            set_target_properties(${target} PROPERTIES VERIFY_INTERFACE_HEADER_SETS ON INTERFACE_HEADER_SETS_TO_VERIFY HEADERS)
        endif()

        set(includes ${interface})
        list(TRANSFORM includes PREPEND "SHELL:-include \"")
        list(TRANSFORM includes APPEND "\"")
        set(unit "${CMAKE_CURRENT_BINARY_DIR}/${target}-interface.c")
        file(GENERATE OUTPUT "${unit}" CONTENT "")
        set(directory "${CMAKE_CURRENT_BINARY_DIR}")
        if(CMAKE_CONFIGURATION_TYPES)
            string(APPEND directory "/$<CONFIG>")
        endif()
        set(graph "${directory}/${target}-interface.c.symbols.json")
        set(exports "${directory}/${target}.exports")
        set(api_target ${target}_interface)
        add_library(${api_target} OBJECT EXCLUDE_FROM_ALL "${unit}")
        set_target_properties(${api_target} PROPERTIES SKIP_LINTING ON C_COMPILER_LAUNCHER "")
        target_include_directories(${api_target} PRIVATE "$<TARGET_PROPERTY:${target},INCLUDE_DIRECTORIES>" "$<TARGET_PROPERTY:${target},INTERFACE_INCLUDE_DIRECTORIES>")
        target_compile_definitions(${api_target} PRIVATE "$<TARGET_PROPERTY:${target},COMPILE_DEFINITIONS>")
        target_compile_features(${api_target} PRIVATE "$<TARGET_PROPERTY:${target},COMPILE_FEATURES>")
        target_compile_options(
            ${api_target}
            PRIVATE "$<TARGET_PROPERTY:${target},COMPILE_OPTIONS>" ${includes} -ffreestanding "SHELL:-Xclang -emit-symbol-graph" "SHELL:-Xclang --symbol-graph-dir=${directory}"
        )
        set_property(SOURCE "${unit}" PROPERTY OBJECT_OUTPUTS "${graph}")
        add_custom_command(
            OUTPUT "${exports}"
            COMMAND "${CMAKE_COMMAND}" "-Dgraph=${graph}" "-Dexports=${exports}" "-Dmacho=${APPLE}" "-Dheaders=${interface}" -P "${CMAKE_CURRENT_FUNCTION_LIST_FILE}"
            DEPENDS ${api_target} "${graph}" "${CMAKE_CURRENT_FUNCTION_LIST_FILE}"
            VERBATIM
        )
        if(APPLE)
            target_link_options(${target} PRIVATE "LINKER:-exported_symbols_list,${exports}")
        else()
            target_link_options(${target} PRIVATE "LINKER:--version-script=${exports}")
        endif()
        target_sources(${target} PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${exports}")
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${exports}")
    endforeach()

    # --- [PACKAGE_METADATA]

    set(${PROJECT_NAME}_HOMEPAGE_URL "${CMAKE_PROJECT_HOMEPAGE_URL}")
    set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
    if(shared_abi)
        install(PACKAGE_INFO ${PROJECT_NAME} EXPORT ${PROJECT_NAME})
    else()
        include(CMakePackageConfigHelpers)
        set(destination "${CMAKE_INSTALL_LIBDIR}/cmake/${PROJECT_NAME}")
        set(config "${PROJECT_NAME}Config")
        set(targets "${config}.cmake")
        if(DEFINED package_dependencies AND package_dependencies)
            set(targets "${PROJECT_NAME}Targets.cmake")
            list(TRANSFORM package_dependencies PREPEND "find_dependency(")
            list(TRANSFORM package_dependencies APPEND " CONFIG)")
            list(JOIN package_dependencies "\n" requires)
            set(config_file "${CMAKE_CURRENT_BINARY_DIR}/${config}.cmake")
            file(
                CONFIGURE
                OUTPUT "${config_file}"
                CONTENT
                    [=[include(CMakeFindDependencyMacro)
@requires@
include("${CMAKE_CURRENT_LIST_DIR}/@targets@")
]=]
                @ONLY
            )
            install(FILES "${config_file}" DESTINATION "${destination}" COMPONENT Development)
        endif()
        set(version_file "${CMAKE_CURRENT_BINARY_DIR}/${config}Version.cmake")
        write_basic_package_version_file("${version_file}" COMPATIBILITY SameMinorVersion ${version_options})
        install(EXPORT ${PROJECT_NAME} FILE "${targets}" NAMESPACE "${PROJECT_NAME}::" DESTINATION "${destination}" COMPONENT Development)
        install(FILES "${version_file}" DESTINATION "${destination}" COMPONENT Development)
    endif()
    install(SBOM ${PROJECT_NAME} EXPORTS ${PROJECT_NAME})

    set(CPACK_PACKAGE_NAME "${PROJECT_NAME}")
    set(CPACK_PACKAGE_VERSION "${PROJECT_VERSION}")
    set(CPACK_SYSTEM_NAME "${CMAKE_SYSTEM_NAME}-${CMAKE_SYSTEM_PROCESSOR}")
    set(CPACK_GENERATOR TXZ)
    set(CPACK_STRIP_FILES TRUE)
    set(CPACK_INSTALL_CMAKE_PROJECTS "${PROJECT_BINARY_DIR};${PROJECT_NAME};ALL;/")
    set(CPACK_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackConfig.cmake")
    set(CPACK_SOURCE_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackSourceConfig.cmake")
    include(CPack)
endfunction()

# --- [COMPOSITION] ----------------------------------------------------------------------

cmake_language(DEFER CALL set_member_options)
