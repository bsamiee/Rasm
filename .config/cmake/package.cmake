include(GNUInstallDirs)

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

# --- [HEADERS]

function(target_interface target)
    file(GLOB_RECURSE headers CONFIGURE_DEPENDS "*.h")
    file(GLOB_RECURSE kernels CONFIGURE_DEPENDS "*.metal")
    file(GLOB_RECURSE documents CONFIGURE_DEPENDS "*.json")
    file(GLOB filters CONFIGURE_DEPENDS listing.jq)
    list(APPEND documents ${filters})
    file(GLOB module CONFIGURE_DEPENDS module.modulemap "*.apinotes")
    set(scope PUBLIC)
    get_property(type TARGET ${target} PROPERTY TYPE)
    if(type STREQUAL INTERFACE_LIBRARY)
        set(scope INTERFACE)
        file(GLOB_RECURSE cxx_headers CONFIGURE_DEPENDS "*.hpp" "*.hxx")
        list(APPEND headers ${cxx_headers})
    endif()

    # --- [CLANG_MODULE]

    if(module)
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS module.modulemap)
        file(STRINGS module.modulemap excluded REGEX "^ *exclude header ")
        list(TRANSFORM excluded REPLACE "^[^\"]*\"([^\"]+)\"$" "${CMAKE_CURRENT_SOURCE_DIR}/\\1")
        list(REMOVE_ITEM headers ${excluded})
        target_sources(${target} INTERFACE FILE_SET clang_module TYPE HEADERS BASE_DIRS "${native_include_root}" FILES ${module})
        set(importer "SHELL:-Xcc ${CMAKE_C${CMAKE_C_STANDARD}_STANDARD_COMPILE_OPTION}")
        target_compile_options(${target} INTERFACE "$<BUILD_INTERFACE:$<$<COMPILE_LANGUAGE:Swift>:${importer};-I${CMAKE_CURRENT_SOURCE_DIR}>>")
        if(NOT type STREQUAL SHARED_LIBRARY)
            cmake_path(RELATIVE_PATH CMAKE_CURRENT_SOURCE_DIR BASE_DIRECTORY "${native_include_root}" OUTPUT_VARIABLE folder)
            target_compile_options(${target} INTERFACE "$<INSTALL_INTERFACE:$<$<COMPILE_LANGUAGE:Swift>:${importer}>>")
            target_include_directories(${target} INTERFACE "$<INSTALL_INTERFACE:$<$<COMPILE_LANGUAGE:Swift>:$<INSTALL_PREFIX>/${CMAKE_INSTALL_INCLUDEDIR}/${folder}>>")
        endif()
    endif()

    # --- [FILE_SETS]

    target_sources(
        ${target}
        ${scope}
        FILE_SET HEADERS
        BASE_DIRS
        "${native_include_root}"
        FILES
        ${headers}
    )
    foreach(set IN ITEMS documents kernels)
        if(${set})
            target_sources(${target} INTERFACE FILE_SET ${set} TYPE SOURCES BASE_DIRS "${native_include_root}" FILES ${${set}})
        endif()
    endforeach()
endfunction()

function(included_headers result)
    set(readers ${ARGN})
    set(reached "")
    while(readers)
        set(included "")
        foreach(reader IN LISTS readers)
            cmake_path(ABSOLUTE_PATH reader NORMALIZE)
            cmake_path(GET reader PARENT_PATH folder)
            file(STRINGS "${reader}" lines REGEX "^[ \t]*#[ \t]*include[ \t]*\"[^\"]+[.]h(pp|xx)?\"")
            foreach(line IN LISTS lines)
                string(REGEX REPLACE "^[^\"]*\"([^\"]+)\".*$" "\\1" name "${line}")
                foreach(header IN ITEMS "${folder}/${name}" "${native_include_root}/${name}")
                    if(EXISTS "${header}" AND NOT header IN_LIST reached AND NOT header IN_LIST included)
                        list(APPEND included "${header}")
                    endif()
                endforeach()
            endforeach()
        endforeach()
        list(APPEND reached ${included})
        set(readers ${included})
    endwhile()
    set(${result} ${reached} PARENT_SCOPE)
endfunction()

function(publish_headers target)
    get_property(type TARGET ${target} PROPERTY TYPE)
    get_property(kernels TARGET ${target} PROPERTY SOURCE_SET_kernels)
    foreach(kernel IN LISTS kernels)
        get_source_file_property(embedded "${kernel}" EMBEDDED_SHADER)
        if(embedded)
            list(REMOVE_ITEM kernels "${kernel}")
            set_property(TARGET ${target} PROPERTY SOURCE_SET_kernels "${kernels}")
        endif()
    endforeach()
    get_property(headers TARGET ${target} PROPERTY HEADER_SET)
    list(FILTER headers INCLUDE REGEX "[.]h$")
    included_headers(reached ${headers} ${kernels})
    list(REMOVE_ITEM reached ${ARGN})
    string(REGEX QUOTE package "${CMAKE_CURRENT_SOURCE_DIR}/")
    set(kernel_headers ${reached})
    list(FILTER kernel_headers INCLUDE REGEX "^${package}")
    if(kernel_headers)
        set(scope PUBLIC)
        if(type STREQUAL INTERFACE_LIBRARY)
            set(scope INTERFACE)
        endif()
        target_sources(
            ${target}
            ${scope}
            FILE_SET kernel_headers
            TYPE
            HEADERS
            BASE_DIRS
            "${native_include_root}"
            FILES
            ${kernel_headers}
        )
    endif()
    if(type STREQUAL SHARED_LIBRARY)
        get_property(components TARGET ${target} PROPERTY HEADER_SET_components)
        set(linked_headers ${reached})
        list(REMOVE_ITEM linked_headers ${kernel_headers})
        string(REGEX QUOTE root "${native_include_root}")
        set(folders ${linked_headers} ${components})
        list(TRANSFORM folders REPLACE "^(${root}/[^/]+/[^/]+).*$" "\\1/module.modulemap;\\1/*.apinotes")
        list(REMOVE_DUPLICATES folders)
        if(folders)
            file(GLOB modules CONFIGURE_DEPENDS ${folders})
            list(APPEND linked_headers ${modules})
        endif()
        if(linked_headers)
            target_sources(${target} INTERFACE FILE_SET linked_headers TYPE HEADERS BASE_DIRS "${native_include_root}" FILES ${linked_headers})
        endif()
    endif()
    if(CMAKE_CXX_CLANG_TIDY)
        get_property(units TARGET ${target} PROPERTY SOURCES)
        list(FILTER units INCLUDE REGEX "[.](cpp|mm)$")
        string(REGEX QUOTE generated "${CMAKE_CURRENT_BINARY_DIR}/")
        list(FILTER units EXCLUDE REGEX "^${generated}")
        included_headers(private_headers ${units})
        list(FILTER private_headers INCLUDE REGEX "^${package}")
        list(REMOVE_ITEM private_headers ${ARGN} ${kernel_headers})
        if(private_headers)
            target_sources(${target} PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS "${native_include_root}" FILES ${private_headers})
        endif()
    endif()
endfunction()

# --- [COMPONENTS]

function(target_components target)
    set_property(TARGET ${target} APPEND PROPERTY COMPONENTS ${ARGN})
endfunction()

function(compose_library target)
    get_property(pending TARGET ${target} PROPERTY COMPONENTS)
    if(NOT pending)
        return()
    endif()
    set(language CXX)
    set(composed "")
    set(headers "")
    while(pending)
        list(POP_FRONT pending component)
        list(APPEND composed ${component})
        get_property(type TARGET ${component} PROPERTY TYPE)
        get_property(units TARGET ${component} PROPERTY SOURCES)
        get_property(published TARGET ${component} PROPERTY HEADER_SET)
        get_property(links TARGET ${component} PROPERTY INTERFACE_LINK_LIBRARIES)
        list(APPEND headers ${published})
        if(type STREQUAL OBJECT_LIBRARY)
            target_link_libraries(${target} PRIVATE "$<BUILD_LOCAL_INTERFACE:${component}>")
        else()
            target_link_libraries(${target} PRIVATE ${component})
        endif()
        if(type STREQUAL STATIC_LIBRARY)
            set_property(TARGET ${target} PROPERTY LINK_LIBRARY_OVERRIDE_${component} WHOLE_ARCHIVE)
        endif()
        if(NOT type STREQUAL INTERFACE_LIBRARY)
            set_property(TARGET ${target} APPEND PROPERTY COMPONENT_OBJECTS "$<TARGET_OBJECTS:${component}>")
        endif()
        if(units MATCHES "[.]mm(;|$)")
            set(language OBJCXX)
        endif()
        list(FILTER links EXCLUDE REGEX "^-|[$/]")
        foreach(link IN LISTS links)
            get_property(imported TARGET ${link} PROPERTY IMPORTED)
            get_property(type TARGET ${link} PROPERTY TYPE)
            if(NOT imported AND NOT type STREQUAL SHARED_LIBRARY AND NOT link IN_LIST composed AND NOT link IN_LIST pending)
                list(APPEND pending ${link})
            endif()
        endforeach()
    endwhile()
    get_property(sources TARGET ${target} PROPERTY SOURCES)
    if(NOT sources)
        set_property(TARGET ${target} PROPERTY LINKER_LANGUAGE ${language})
    endif()
    get_property(owned TARGET ${target} PROPERTY HEADER_SET)
    list(FILTER headers INCLUDE REGEX "[.]h$")
    list(REMOVE_DUPLICATES headers)
    list(REMOVE_ITEM headers ${owned})
    if(headers)
        target_sources(${target} INTERFACE FILE_SET components TYPE HEADERS BASE_DIRS "${native_include_root}" FILES ${headers})
    endif()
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
        add_custom_command(
            TARGET ${target}
            PRE_LINK
            COMMAND
                "${CMAKE_COMMAND}" "-Dnm=${CMAKE_NM}" "-Dobjects=$<TARGET_OBJECTS:${target}>;$<TARGET_GENEX_EVAL:${target},$<TARGET_PROPERTY:${target},COMPONENT_OBJECTS>>" "-Dprefixes=${prefixes}"
                "-Dexports=${exports}" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/exports.cmake"
            VERBATIM
        )
        target_link_options(${target} PRIVATE "LINKER:/DEF:${exports}")
    else()
        list(JOIN prefixes "*; " prefixes)
        file(CONFIGURE OUTPUT "${exports}" CONTENT "{ global: ${prefixes}*; local: *; };")
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${exports}")
        target_link_options(${target} PRIVATE "LINKER:--version-script,${exports}" "$<$<NOT:$<BOOL:${TOOLCHAIN_SANITIZERS}>>:LINKER:-z,defs>")
    endif()
endfunction()

# --- [HEADER_UNITS]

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
    set(cpp CXX)
    if(OBJCXX IN_LIST producer)
        set(cpp OBJCXX)
    endif()
    foreach(set IN LISTS owned exported)
        set(scope INTERFACE)
        if(set IN_LIST owned)
            set(scope PRIVATE)
        endif()
        get_property(headers TARGET ${target} PROPERTY HEADER_SET_${set})
        list(FILTER headers INCLUDE REGEX "[.]h(pp|xx)?$")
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
    get_directory_property(project DIRECTORY "${source}" DEFINITION PROJECT_NAME)
    cmake_path(RELATIVE_PATH source BASE_DIRECTORY "${native_include_root}" OUTPUT_VARIABLE package)
    set(folder "${CMAKE_BINARY_DIR}/interface/${project}")
    set(interface_digest "${folder}/digest")
    set(interface_layout "${folder}/layout.metal")
    set(interface_include "${folder}/include")
    set(interface_header "${interface_include}/${package}/interface_digest.h")
    get_property(declared SOURCE "${interface_digest}" PROPERTY GENERATED)
    if(NOT declared)
        set(headers "$<FILTER:$<TARGET_PROPERTY:${target},HEADER_SET>;$<TARGET_PROPERTY:${target},HEADER_SET_components>,INCLUDE,[.]h$>")
        set(script "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/digest.cmake")
        string(REGEX REPLACE "^[^-]+-" "" name "${project}")
        string(MAKE_C_IDENTIFIER "${name}_interface_digest" constant)
        add_custom_command(
            OUTPUT "${interface_digest}" "${interface_layout}" "${interface_header}"
            COMMAND
                "${CMAKE_COMMAND}" "-Dinterface_root=${native_include_root}" "-Dinterface_headers=${headers}" "-Dinterface_depfile=${folder}/dependencies"
                "-Dinterface_output=${interface_digest};${interface_layout};${interface_header}"
                "-Dinterface_content=@digest@;[[visible]] void layout_@digest@() {};#pragma once\\n\\nconstexpr unsigned long long ${constant} = 0x@digest@\\;" -P "${script}"
            DEPENDS "${headers}" "${script}"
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
    if(NOT TARGET ${PROJECT_NAME}_digest)
        add_custom_target(${PROJECT_NAME}_digest DEPENDS "${interface_header}")
        get_directory_property(members BUILDSYSTEM_TARGETS)
        foreach(member IN LISTS members)
            get_property(type TARGET ${member} PROPERTY TYPE)
            if(type STREQUAL OBJECT_LIBRARY)
                target_include_directories(${member} PRIVATE "${interface_include}")
                add_dependencies(${member} ${PROJECT_NAME}_digest)
            endif()
        endforeach()
    endif()
    add_custom_command(
        TARGET ${target}
        POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${interface_digest}" "$<TARGET_FILE:${target}>.digest"
        VERBATIM
    )
endfunction()

# --- [PACKAGE_DEPENDENCIES]

function(linked_packages result)
    set(packages "")
    if(DEFINED package_dependencies)
        set(packages ${package_dependencies})
    endif()
    foreach(target IN LISTS ARGN)
        get_property(links TARGET ${target} PROPERTY INTERFACE_LINK_LIBRARIES)
        list(TRANSFORM links REPLACE "^\\$<LINK_ONLY:(.+)>$" "\\1")
        list(FILTER links EXCLUDE REGEX "^-|[$/]")
        foreach(link IN LISTS links)
            get_property(imported TARGET ${link} PROPERTY IMPORTED)
            get_property(type TARGET ${link} PROPERTY TYPE)
            get_property(source TARGET ${link} PROPERTY SOURCE_DIR)
            if(NOT imported)
                get_directory_property(package DIRECTORY "${source}" DEFINITION PROJECT_NAME)
                if(type STREQUAL SHARED_LIBRARY)
                    set(package ${link})
                endif()
                list(APPEND packages ${package})
            endif()
        endforeach()
    endforeach()
    list(REMOVE_DUPLICATES packages)
    list(REMOVE_ITEM packages ${PROJECT_NAME})
    set(${result} ${packages} PARENT_SCOPE)
endfunction()

# --- [MEMBERS]

function(package_member)
    cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)
    get_directory_property(targets BUILDSYSTEM_TARGETS)

    # --- [PUBLICATION]

    if(PROJECT_VERSION)
        foreach(target IN LISTS targets)
            compose_library(${target})
        endforeach()
        set(stated "")
        foreach(target IN LISTS targets)
            get_property(owned TARGET ${target} PROPERTY HEADER_SETS)
            get_property(exported TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
            foreach(set IN LISTS owned exported)
                get_property(headers TARGET ${target} PROPERTY HEADER_SET_${set})
                list(APPEND stated ${headers})
            endforeach()
        endforeach()
        foreach(target IN LISTS targets)
            publish_headers(${target} ${stated})
        endforeach()
    endif()

    # --- [TARGETS]

    set(compile
        -Weverything
        -Wno-align-mismatch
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
        -Wno-thread-safety-negative
        -Wno-undefined-func-template
        "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,23>>:-Wno-lifetime-safety-lifetimebound-violation>"
        -ferror-limit=0
        "$<$<AND:$<BOOL:${TOOLCHAIN_SANITIZERS}>,$<PLATFORM_ID:Darwin>>:-O0>"
        "$<$<COMPILE_LANGUAGE:C>:-Wno-declaration-after-statement>"
        "$<$<COMPILE_LANGUAGE:C>:-Wno-empty-translation-unit>"
        "$<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fobjc-arc>"
    )
    if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$" OR x86_64 IN_LIST CMAKE_OSX_ARCHITECTURES)
        list(APPEND compile -fmax-type-align=8)
    endif()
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
    set(extensions h "h(pp|xx)")
    set(standards c_std_${CMAKE_C_STANDARD} cxx_std_${CMAKE_CXX_STANDARD})
    set(packaged "")
    set(shared "")
    foreach(target IN LISTS targets)
        get_property(type TARGET ${target} PROPERTY TYPE)
        get_property(exported TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        get_property(sources TARGET ${target} PROPERTY INTERFACE_SOURCE_SETS)
        set(headers "")
        foreach(set IN LISTS exported)
            get_property(files TARGET ${target} PROPERTY HEADER_SET_${set})
            list(APPEND headers ${files})
        endforeach()
        if(type STREQUAL SHARED_LIBRARY)
            list(FILTER headers INCLUDE REGEX "[.]h$")
        endif()
        set(optimization ${lto_compile})
        if(PROJECT_VERSION AND (headers OR sources) AND type MATCHES "^(INTERFACE|STATIC|SHARED)_LIBRARY$")
            list(APPEND packaged ${target})
            if(type STREQUAL STATIC_LIBRARY)
                set(optimization "")
            endif()
            set(scope PUBLIC)
            if(type STREQUAL INTERFACE_LIBRARY)
                set(scope INTERFACE)
            endif()
            foreach(extension standard IN ZIP_LISTS extensions standards)
                if(headers MATCHES "[.]${extension}(;|$)")
                    target_compile_features(${target} ${scope} ${standard})
                endif()
            endforeach()
        endif()
        get_property(stated TARGET ${target} PROPERTY COMPILE_OPTIONS)
        set_property(TARGET ${target} PROPERTY COMPILE_OPTIONS ${compile} ${optimization} ${stated})
        get_property(stated TARGET ${target} PROPERTY LINK_OPTIONS)
        set_property(TARGET ${target} PROPERTY LINK_OPTIONS "$<$<LINK_LANGUAGE:OBJC,OBJCXX>:-fobjc-link-runtime>" ${lto_link} ${stated})
        if(type MATCHES "^(OBJECT|SHARED)_LIBRARY$" OR (type STREQUAL STATIC_LIBRARY AND headers MATCHES "[.]h(;|$)"))
            set_target_properties(
                ${target}
                PROPERTIES C_VISIBILITY_PRESET default CXX_VISIBILITY_PRESET default OBJC_VISIBILITY_PRESET default OBJCXX_VISIBILITY_PRESET default
            )
        endif()
        if(CMAKE_CXX_CLANG_TIDY)
            get_property(owned TARGET ${target} PROPERTY HEADER_SETS)
            list(REMOVE_ITEM exported ${owned})
            if(type STREQUAL INTERFACE_LIBRARY)
                target_compile_options(${target} INTERFACE "$<BUILD_LOCAL_INTERFACE:${compile}>")
            elseif(type STREQUAL SHARED_LIBRARY)
                set(exported "")
            endif()
            verify_headers(${target} PRIVATE "${owned}")
            verify_headers(${target} INTERFACE "${exported}")
            if(owned OR exported)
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

    set(${PROJECT_NAME}_COMPAT_VERSION "${PROJECT_VERSION_MAJOR}.${PROJECT_VERSION_MINOR}")
    set(${PROJECT_NAME}_HOMEPAGE_URL "${CMAKE_PROJECT_HOMEPAGE_URL}")
    set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
    set(exports "")
    set(archives "")
    set(version_options ARCH_INDEPENDENT)
    set(modules "")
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
            set(beside "\$ORIGIN")
            if(APPLE)
                set(beside "@loader_path")
            endif()
            set_property(TARGET ${target} APPEND PROPERTY BUILD_RPATH "${beside}")
            set_property(TARGET ${target} APPEND PROPERTY INSTALL_RPATH "${beside}")
            set_target_properties(${target} PROPERTIES MACHO_COMPATIBILITY_VERSION "${PROJECT_VERSION}" MACHO_CURRENT_VERSION "${PROJECT_VERSION}")
            install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallibsym" DESTINATION "${CMAKE_INSTALL_DATADIR}/${target}" COMPONENT Symbols OPTIONAL EXCLUDE_FROM_ALL)
        else()
            list(APPEND archives ${target})
            if(type STREQUAL STATIC_LIBRARY)
                set(version_options "")
            endif()
        endif()
        get_property(headers TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        get_property(sources TARGET ${target} PROPERTY INTERFACE_SOURCE_SETS)
        foreach(set IN LISTS sources)
            get_property(files TARGET ${target} PROPERTY SOURCE_SET_${set})
            list(APPEND modules ${files})
        endforeach()
        add_library(${export}::${target} ALIAS ${target})
        list(TRANSFORM headers PREPEND "FILE_SET;")
        list(TRANSFORM sources REPLACE "^(.+)$" "FILE_SET;\\1;DESTINATION;${CMAKE_INSTALL_INCLUDEDIR}")
        install(TARGETS ${target} EXPORT ${export} ${component} ${headers} ${sources})
        if(TARGET ${target}_metallib)
            install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallib" DESTINATION "${CMAKE_INSTALL_DATADIR}/${target}")
        endif()
    endforeach()

    # --- [PACKAGE_METADATA]

    if(archives)
        include(CMakePackageConfigHelpers)
        set(destination "${CMAKE_INSTALL_LIBDIR}/cmake/${PROJECT_NAME}")
        set(config "${CMAKE_CURRENT_BINARY_DIR}/${PROJECT_NAME}Config")
        linked_packages(requires ${archives})
        set(package_dependencies ${requires} PARENT_SCOPE)
        list(TRANSFORM requires REPLACE "^(.+)$" "find_dependency(\\1 CONFIG)")
        list(JOIN requires "\n" requires)
        list(FILTER modules INCLUDE REGEX "[.]cmake$")
        cmake_path(RELATIVE_PATH CMAKE_INSTALL_INCLUDEDIR BASE_DIRECTORY "${destination}" OUTPUT_VARIABLE includes)
        string(REPLACE "${native_include_root}/" "" modules "${modules}")
        list(TRANSFORM modules REPLACE "^(.+)$" "include(\"\${CMAKE_CURRENT_LIST_DIR}/${includes}/\\1\")")
        list(JOIN modules "\n" modules)
        file(CONFIGURE OUTPUT "${config}.cmake" CONTENT "include(CMakeFindDependencyMacro)\n@requires@\ninclude(\"\${CMAKE_CURRENT_LIST_DIR}/@PROJECT_NAME@Targets.cmake\")\n@modules@\n" @ONLY)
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
