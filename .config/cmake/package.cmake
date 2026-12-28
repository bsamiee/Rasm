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

# --- [LTO] ------------------------------------------------------------------------------

set(TOOLCHAIN_LTO OFF CACHE BOOL "Compile and link Release targets with ThinLTO")
set(TOOLCHAIN_LTO_CACHE_DIR "$ENV{TOOLCHAIN_LTO_CACHE_DIR}" CACHE PATH "Incremental ThinLTO cache directory of Release links")
set(TOOLCHAIN_LTO_CACHE_EXPIRATION 86400 CACHE STRING "Seconds a ThinLTO cache entry no link reads stays before the linker prunes it")
set(TOOLCHAIN_LTO_CACHE_PERCENT 10 CACHE STRING "ThinLTO cache limit of Apple links as a percentage of available disk space")
set(TOOLCHAIN_LTO_CACHE_BYTES 8g CACHE STRING "ThinLTO cache limit of other links in bytes, with optional k, m or g suffix")

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FRAMEWORKS]

function(target_frameworks target scope)
    cmake_parse_arguments(PARSE_ARGN link "" "" "NEEDED")
    foreach(framework IN LISTS link_UNPARSED_ARGUMENTS link_NEEDED)
        find_library(${framework}_framework ${framework} NO_CACHE REQUIRED)
        set(feature FRAMEWORK)
        if(framework IN_LIST link_NEEDED)
            set(feature NEEDED_FRAMEWORK)
        endif()
        target_link_libraries(${target} ${scope} "$<BUILD_INTERFACE:$<LINK_LIBRARY:${feature},${${framework}_framework}>>" "$<INSTALL_INTERFACE:$<LINK_LIBRARY:${feature},${framework}>>")
    endforeach()
endfunction()

# --- [EXPORTS]

function(target_exports target)
    set(prefixes ${ARGN})
    set(exports "${CMAKE_CURRENT_BINARY_DIR}/${target}.exports")
    if(APPLE)
        list(TRANSFORM prefixes REPLACE "^(.+)$" "LINKER:-exported_symbol,_\\1*")
        target_link_options(${target} PRIVATE ${prefixes})
    elseif(WIN32)
        list(JOIN prefixes "|" prefixes)
        execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=llvm-nm OUTPUT_VARIABLE nm OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
        add_custom_command(
            TARGET ${target}
            PRE_LINK
            COMMAND "${CMAKE_COMMAND}" "-Dnm=${nm}" "-Dobjects=$<TARGET_OBJECTS:${target}>" "-Dprefixes=${prefixes}" "-Dexports=${exports}" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/exports.cmake"
            VERBATIM
        )
        target_link_options(${target} PRIVATE "LINKER:/DEF:${exports}")
    else()
        list(JOIN prefixes "*; " prefixes)
        file(CONFIGURE OUTPUT "${exports}" CONTENT "{ global: ${prefixes}*; local: *; };")
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${exports}")
        target_link_options(${target} PRIVATE "LINKER:--version-script,${exports}")
    endif()
endfunction()

# --- [HEADERS]

function(target_interface target)
    set(root "${CMAKE_SOURCE_DIR}/libs/cpp")
    file(GLOB_RECURSE headers CONFIGURE_DEPENDS "*.h")
    file(GLOB_RECURSE kernels CONFIGURE_DEPENDS "*.metal")
    foreach(kernel IN LISTS kernels)
        get_source_file_property(embedded "${kernel}" EMBEDDED_SHADER)
        if(embedded)
            list(REMOVE_ITEM kernels "${kernel}")
        endif()
    endforeach()
    file(GLOB_RECURSE private_headers CONFIGURE_DEPENDS "*.hpp")
    file(GLOB module CONFIGURE_DEPENDS module.modulemap "*.apinotes")
    set(scope PUBLIC)
    get_property(type TARGET ${target} PROPERTY TYPE)
    if(type STREQUAL INTERFACE_LIBRARY)
        set(scope INTERFACE)
    endif()
    if(NOT type STREQUAL SHARED_LIBRARY)
        target_compile_features(${target} ${scope} c_std_${CMAKE_C_STANDARD})
    endif()
    if(type STREQUAL STATIC_LIBRARY)
        set_target_properties(
            ${target}
            PROPERTIES C_VISIBILITY_PRESET default CXX_VISIBILITY_PRESET default OBJC_VISIBILITY_PRESET default OBJCXX_VISIBILITY_PRESET default
        )
    endif()

    # --- [CLANG_MODULE]

    if(module)
        include(GNUInstallDirs)
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS module.modulemap)
        file(STRINGS module.modulemap excluded REGEX "^ *exclude header ")
        list(TRANSFORM excluded REPLACE "^[^\"]*\"([^\"]+)\"$" "${CMAKE_CURRENT_SOURCE_DIR}/\\1")
        list(REMOVE_ITEM headers ${excluded})
        set(importer "$<$<COMPILE_LANGUAGE:Swift>:SHELL:-Xcc ${CMAKE_C${CMAKE_C_STANDARD}_STANDARD_COMPILE_OPTION}>")
        if(type STREQUAL SHARED_LIBRARY)
            set(importer "$<BUILD_INTERFACE:${importer}>")
        endif()
        cmake_path(RELATIVE_PATH CMAKE_CURRENT_SOURCE_DIR BASE_DIRECTORY "${root}" OUTPUT_VARIABLE folder)
        target_sources(${target} INTERFACE FILE_SET clang_module TYPE HEADERS BASE_DIRS "${root}" FILES ${module})
        target_compile_options(${target} INTERFACE "${importer}" "$<BUILD_INTERFACE:$<$<COMPILE_LANGUAGE:Swift>:-I${CMAKE_CURRENT_SOURCE_DIR}>>")
        target_include_directories(${target} INTERFACE "$<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}/${folder}>")
    endif()

    # --- [KERNEL_HEADERS]

    set(kernel_headers "")
    set(readers ${headers} ${kernels})
    while(readers AND private_headers)
        set(included "")
        foreach(reader IN LISTS readers)
            cmake_path(GET reader PARENT_PATH folder)
            file(STRINGS "${reader}" lines REGEX "^[ \t]*#[ \t]*include[ \t]*\"[^\"]+[.]hpp\"")
            foreach(line IN LISTS lines)
                string(REGEX REPLACE "^[^\"]*\"([^\"]+)\".*$" "\\1" name "${line}")
                list(APPEND included "${folder}/${name}" "${root}/${name}")
            endforeach()
        endforeach()
        set(readers "")
        foreach(header IN LISTS private_headers)
            if(header IN_LIST included)
                list(APPEND readers "${header}")
            endif()
        endforeach()
        list(APPEND kernel_headers ${readers})
        list(REMOVE_ITEM private_headers ${readers})
    endwhile()

    # --- [FILE_SETS]

    target_sources(
        ${target}
        ${scope}
        FILE_SET HEADERS
        BASE_DIRS
        "${root}"
        FILES
        ${headers}
    )
    if(kernels)
        target_sources(${target} INTERFACE FILE_SET kernels TYPE SOURCES BASE_DIRS "${root}" FILES ${kernels})
    endif()
    if(kernel_headers)
        target_sources(
            ${target}
            ${scope}
            FILE_SET kernel_headers
            TYPE
            HEADERS
            BASE_DIRS
            "${root}"
            FILES
            ${kernel_headers}
        )
    endif()
    if(private_headers AND type STREQUAL SHARED_LIBRARY)
        target_sources(${target} PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS "${root}" FILES ${private_headers})
    endif()
endfunction()

function(verify_headers target scope sets)
    list(REMOVE_ITEM sets clang_module)
    if(sets)
        set_target_properties(${target} PROPERTIES VERIFY_${scope}_HEADER_SETS ON ${scope}_HEADER_SETS_TO_VERIFY "${sets}")
    endif()
endfunction()

function(header_commands target owned exported)
    get_property(sources TARGET ${target} PROPERTY SOURCES)
    set(producer "")
    foreach(source IN LISTS sources)
        get_source_file_property(language "${source}" TARGET_DIRECTORY ${target} LANGUAGE)
        list(APPEND producer "${language}")
    endforeach()
    if(NOT sources)
        get_property(producer TARGET ${target} PROPERTY LINKER_LANGUAGE)
    endif()
    set(cpp CXX)
    if(OBJCXX IN_LIST producer AND NOT CXX IN_LIST producer)
        set(cpp OBJCXX)
    endif()
    foreach(set IN LISTS owned exported)
        set(scope INTERFACE)
        if(set IN_LIST owned)
            set(scope PRIVATE)
        endif()
        get_property(headers TARGET ${target} PROPERTY HEADER_SET_${set})
        list(FILTER headers INCLUDE REGEX "\\.h(pp)?$")
        foreach(header IN LISTS headers)
            cmake_path(ABSOLUTE_PATH header NORMALIZE)
            get_source_file_property(language "${header}" TARGET_DIRECTORY ${target} LANGUAGE)
            if(NOT language)
                set(language ${cpp})
                if(header MATCHES "\\.h$")
                    set(language C)
                endif()
                set_property(SOURCE "${header}" TARGET_DIRECTORY ${target} PROPERTY LANGUAGE ${language})
            endif()
            list(APPEND ${scope}_${language} "${header}")
        endforeach()
    endforeach()

    set(dialects c c++ objective-c objective-c++)
    set(languages C CXX OBJC OBJCXX)
    foreach(language dialect IN ZIP_LISTS languages dialects)
        foreach(scope IN ITEMS PRIVATE INTERFACE)
            if(${scope}_${language})
                string(REGEX REPLACE "^OBJ" "" family "${language}")
                set(standard "${CMAKE_${language}${CMAKE_${family}_STANDARD}_STANDARD_COMPILE_OPTION}")
                cmake_language(
                    EVAL CODE
                        "cmake_language(DEFER DIRECTORY [[${CMAKE_SOURCE_DIR}]] CALL database_headers [[${target}]] ${scope} ${language} [[${${scope}_${language}}]] [[-x${dialect}-header;${standard}]])"
                )
            endif()
        endforeach()
    endforeach()
endfunction()

function(
    database_headers
    target
    scope
    language
    headers
    options
)
    set(entries ${target}_${scope}_${language}_database)
    add_library(${entries} OBJECT EXCLUDE_FROM_ALL)
    target_sources(${entries} PRIVATE FILE_SET SOURCES FILES ${headers})
    set_property(FILE_SET SOURCES TARGET ${entries} PROPERTY LANGUAGE ${language})
    set_property(FILE_SET SOURCES TARGET ${entries} PROPERTY COMPILE_OPTIONS "${options}")
    get_property(type TARGET ${target} PROPERTY TYPE)
    if(NOT type STREQUAL INTERFACE_LIBRARY)
        foreach(
            property
            IN
            ITEMS
                COMPILE_DEFINITIONS
                COMPILE_FEATURES
                COMPILE_OPTIONS
                INCLUDE_DIRECTORIES
                LINK_LIBRARIES
                DISABLE_PRECOMPILE_HEADERS
                PRECOMPILE_HEADERS
                PRECOMPILE_HEADERS_REUSE_FROM
                POSITION_INDEPENDENT_CODE
                ${language}_VISIBILITY_PRESET
        )
            get_property(stated TARGET ${target} PROPERTY ${property})
            if(DEFINED stated)
                set_property(TARGET ${entries} PROPERTY ${property} "${stated}")
            endif()
        endforeach()
    endif()
    if(scope STREQUAL INTERFACE)
        target_link_libraries(${entries} PRIVATE ${target})
    endif()
endfunction()

# --- [INTERFACE_DIGEST]

function(interface_digest target)
    get_property(source TARGET ${target} PROPERTY SOURCE_DIR)
    get_property(sets TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
    get_property(base TARGET ${target} PROPERTY HEADER_DIRS)
    cmake_path(ABSOLUTE_PATH base BASE_DIRECTORY "${source}" NORMALIZE)
    cmake_path(RELATIVE_PATH source BASE_DIRECTORY "${base}" OUTPUT_VARIABLE package)
    set(folder "${CMAKE_BINARY_DIR}/interface/${target}")
    set(interface_digest "${folder}/digest")
    set(interface_layout "${folder}/layout.metal")
    set(interface_include "${folder}/include")
    set(interface_header "${interface_include}/${package}/interface_digest.h")
    get_property(declared SOURCE "${interface_digest}" PROPERTY GENERATED)
    if(NOT declared)
        set(headers "")
        foreach(set IN LISTS sets)
            get_property(files TARGET ${target} PROPERTY HEADER_SET_${set})
            list(APPEND headers ${files})
        endforeach()
        list(FILTER headers INCLUDE REGEX "\\.h$")
        list(TRANSFORM headers REPLACE "^([^/].*)$" "${source}/\\1")
        set(script "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/digest.cmake")
        string(REGEX REPLACE "^[^-]+-" "" name "${target}")
        string(MAKE_C_IDENTIFIER "${name}_interface_digest" constant)
        add_custom_command(
            OUTPUT "${interface_digest}" "${interface_layout}" "${interface_header}"
            COMMAND
                "${CMAKE_COMMAND}" "-Dinterface_root=${base}" "-Dinterface_headers=${headers}" "-Dinterface_depfile=${folder}/dependencies"
                "-Dinterface_output=${interface_digest};${interface_layout};${interface_header}"
                "-Dinterface_content=@digest@;[[visible]] void layout_@digest@() {};#pragma once\\n\\nconstexpr unsigned long long ${constant} = 0x@digest@\\;" -P "${script}"
            DEPENDS ${headers} "${script}"
            DEPFILE "${folder}/dependencies"
            CODEGEN
            VERBATIM
        )
    endif()
    return(PROPAGATE interface_digest interface_layout interface_include interface_header)
endfunction()

function(add_interface_digest target)
    interface_digest(${target})
    target_sources(${target} PUBLIC FILE_SET interface_digest TYPE HEADERS BASE_DIRS "${interface_include}" FILES "${interface_header}")
    add_custom_target(${target}_digest DEPENDS "${interface_header}")
    get_directory_property(members BUILDSYSTEM_TARGETS)
    foreach(member IN LISTS members)
        get_property(type TARGET ${member} PROPERTY TYPE)
        if(type STREQUAL OBJECT_LIBRARY)
            target_include_directories(${member} PRIVATE "${interface_include}")
            add_dependencies(${member} ${target}_digest)
        endif()
    endforeach()
    add_custom_command(
        TARGET ${target}
        POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${interface_digest}" "$<TARGET_FILE:${target}>.digest"
        VERBATIM
    )
endfunction()

# --- [MEMBERS]

function(package_member)
    cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)

    # --- [TARGETS]

    set(compile
        -Weverything
        -Wno-c++98-compat-pedantic
        -Wno-c23-extensions
        -Wno-missing-designated-field-initializers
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
        "$<$<COMPILE_LANGUAGE:C>:-Wno-declaration-after-statement>"
        "$<$<COMPILE_LANGUAGE:C>:-Wno-empty-translation-unit>"
        "$<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fobjc-arc>"
    )
    set(lto_compile "")
    set(lto_link "")
    if(TOOLCHAIN_LTO AND NOT TOOLCHAIN_SANITIZERS)
        set(lto_compile "$<$<CONFIG:Release>:-flto=thin>")
        set(lto_link -flto=thin)
        if(TOOLCHAIN_LTO_CACHE_DIR)
            set(lto_policy "prune_after=${TOOLCHAIN_LTO_CACHE_EXPIRATION}s:cache_size_bytes=${TOOLCHAIN_LTO_CACHE_BYTES}")
            if(APPLE)
                list(
                    APPEND lto_link
                    "LINKER:-cache_path_lto,${TOOLCHAIN_LTO_CACHE_DIR}"
                    "LINKER:-prune_after_lto,${TOOLCHAIN_LTO_CACHE_EXPIRATION}"
                    "LINKER:-max_relative_cache_size_lto,${TOOLCHAIN_LTO_CACHE_PERCENT}"
                )
            elseif(WIN32)
                list(APPEND lto_link "LINKER:/lldltocache:${TOOLCHAIN_LTO_CACHE_DIR}" "LINKER:/lldltocachepolicy:${lto_policy}")
            else()
                list(APPEND lto_link "LINKER:--thinlto-cache-dir=${TOOLCHAIN_LTO_CACHE_DIR}" "LINKER:--thinlto-cache-policy=${lto_policy}")
            endif()
        endif()
        list(TRANSFORM lto_link REPLACE "^(.+)$" "$<$<CONFIG:Release>:\\1>")
    endif()
    get_directory_property(targets BUILDSYSTEM_TARGETS)
    set(packaged "")
    set(shared "")
    foreach(target IN LISTS targets)
        get_property(stated TARGET ${target} PROPERTY COMPILE_OPTIONS)
        set_property(TARGET ${target} PROPERTY COMPILE_OPTIONS ${compile} ${lto_compile} ${stated})
        get_property(stated TARGET ${target} PROPERTY LINK_OPTIONS)
        set_property(TARGET ${target} PROPERTY LINK_OPTIONS "$<$<LINK_LANGUAGE:OBJC,OBJCXX>:-fobjc-link-runtime>" ${lto_link} ${stated})
        get_property(type TARGET ${target} PROPERTY TYPE)
        if(type MATCHES "^(OBJECT|SHARED)_LIBRARY$")
            set_target_properties(
                ${target}
                PROPERTIES C_VISIBILITY_PRESET default CXX_VISIBILITY_PRESET default OBJC_VISIBILITY_PRESET default OBJCXX_VISIBILITY_PRESET default
            )
        endif()
        get_property(exported TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        if(PROJECT_VERSION AND HEADERS IN_LIST exported AND type MATCHES "^(INTERFACE|STATIC|SHARED)_LIBRARY$")
            list(APPEND packaged ${target})
        endif()
        if(CMAKE_CXX_CLANG_TIDY)
            get_property(owned TARGET ${target} PROPERTY HEADER_SETS)
            list(REMOVE_ITEM exported ${owned})
            verify_headers(${target} PRIVATE "${owned}")
            if(type STREQUAL INTERFACE_LIBRARY)
                target_compile_options(${target} INTERFACE "$<BUILD_LOCAL_INTERFACE:${compile}>")
            endif()
            if(NOT type STREQUAL SHARED_LIBRARY)
                verify_headers(${target} INTERFACE "${exported}")
            endif()
            if(owned OR (exported AND NOT type STREQUAL SHARED_LIBRARY))
                header_commands(${target} "${owned}" "${exported}")
            endif()
        elseif(type STREQUAL SHARED_LIBRARY)
            list(APPEND shared ${target})
        endif()
    endforeach()

    # --- [DEBUG_INFO]

    if(APPLE AND shared AND CMAKE_BUILD_TYPE MATCHES "^Rel")
        execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=dsymutil OUTPUT_VARIABLE dsymutil OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
        foreach(target IN LISTS shared)
            target_link_options(${target} PRIVATE "$<$<CONFIG:Release>:LINKER:-object_path_lto,${CMAKE_CURRENT_BINARY_DIR}/CMakeFiles/${target}.dir/lto>")
            add_custom_command(
                TARGET ${target}
                POST_BUILD
                COMMAND "${CMAKE_COMMAND}" -E rm -rf "$<TARGET_FILE:${target}>.dSYM"
                COMMAND "${dsymutil}" "$<TARGET_FILE:${target}>"
                VERBATIM
            )
            set_property(TARGET ${target} APPEND PROPERTY ADDITIONAL_CLEAN_FILES "$<TARGET_FILE:${target}>.dSYM")
        endforeach()
    endif()
    if(NOT packaged)
        return()
    endif()

    # --- [INTERFACE]

    include(GNUInstallDirs)
    set(${PROJECT_NAME}_HOMEPAGE_URL "${CMAKE_PROJECT_HOMEPAGE_URL}")
    set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
    set(exports "")
    set(version_options ARCH_INDEPENDENT)
    foreach(target IN LISTS packaged)
        get_property(type TARGET ${target} PROPERTY TYPE)
        set(export ${PROJECT_NAME})
        set(component COMPONENT Development)
        if(type STREQUAL SHARED_LIBRARY)
            set(export ${target})
            list(APPEND exports ${target})
            set(component "")
            install(PACKAGE_INFO ${target} EXPORT ${target} PROJECT ${PROJECT_NAME})
            add_interface_digest(${target})
            target_compile_features(${target} PUBLIC c_std_${CMAKE_C_STANDARD})
            set_target_properties(${target} PROPERTIES MACHO_COMPATIBILITY_VERSION "${PROJECT_VERSION}" MACHO_CURRENT_VERSION "${PROJECT_VERSION}")
        elseif(type STREQUAL STATIC_LIBRARY)
            set(version_options "")
        endif()
        get_property(headers TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        get_property(sources TARGET ${target} PROPERTY INTERFACE_SOURCE_SETS)
        list(TRANSFORM headers PREPEND "FILE_SET;")
        list(TRANSFORM sources REPLACE "^(.+)$" "FILE_SET;\\1;DESTINATION;${CMAKE_INSTALL_INCLUDEDIR}")
        install(TARGETS ${target} EXPORT ${export} ${component} ${headers} ${sources})
        if(TARGET ${target}_metallib)
            install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallib" DESTINATION "${CMAKE_INSTALL_DATADIR}/${target}")
        endif()
    endforeach()

    # --- [PACKAGE_METADATA]

    if(NOT exports STREQUAL packaged)
        include(CMakePackageConfigHelpers)
        set(destination "${CMAKE_INSTALL_LIBDIR}/cmake/${PROJECT_NAME}")
        set(config "${CMAKE_CURRENT_BINARY_DIR}/${PROJECT_NAME}Config")
        set(requires "")
        if(DEFINED package_dependencies)
            list(TRANSFORM package_dependencies REPLACE "^(.+)$" "find_dependency(\\1 CONFIG)" OUTPUT_VARIABLE requires)
            list(JOIN requires "\n" requires)
        endif()
        file(CONFIGURE OUTPUT "${config}.cmake" CONTENT "include(CMakeFindDependencyMacro)\n@requires@\ninclude(\"\${CMAKE_CURRENT_LIST_DIR}/@PROJECT_NAME@Targets.cmake\")\n" @ONLY)
        write_basic_package_version_file("${config}Version.cmake" COMPATIBILITY SameMinorVersion ${version_options})
        install(EXPORT ${PROJECT_NAME} FILE "${PROJECT_NAME}Targets.cmake" NAMESPACE "${PROJECT_NAME}::" DESTINATION "${destination}" COMPONENT Development)
        install(FILES "${config}.cmake" "${config}Version.cmake" DESTINATION "${destination}" COMPONENT Development)
        list(APPEND exports ${PROJECT_NAME})
    endif()
    install(SBOM ${PROJECT_NAME} EXPORTS ${exports})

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

cmake_language(DEFER CALL package_member)
