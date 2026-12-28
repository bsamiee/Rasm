include_guard(GLOBAL)
include("${CMAKE_CURRENT_LIST_DIR}/../../../../.config/cmake/package.cmake")
include("${CMAKE_CURRENT_LIST_DIR}/inventory.cmake")
enable_testing()

# --- [OPERATIONS] -----------------------------------------------------------------------

function(require_relocated_path prefix path kind subject)
    if(NOT IS_ABSOLUTE "${path}" OR NOT IS_READABLE "${path}" OR (kind STREQUAL "directory" AND NOT IS_DIRECTORY "${path}") OR (kind STREQUAL "file" AND IS_DIRECTORY "${path}"))
        message(FATAL_ERROR "${subject} requires a readable ${kind}\npath: ${path}")
    endif()
    cmake_path(IS_PREFIX prefix "${path}" NORMALIZE addressed_inside)
    file(REAL_PATH "${path}" resolved)
    cmake_path(IS_PREFIX prefix "${resolved}" resolved_inside)
    if(NOT addressed_inside OR NOT resolved_inside)
        message(FATAL_ERROR "${subject} reaches outside the relocated package\npath: ${path}\nresolved: ${resolved}\nprefix: ${prefix}")
    endif()
endfunction()

function(require_relocated_target prefix target)
    get_property(type TARGET ${target} PROPERTY TYPE)
    if(NOT type STREQUAL "INTERFACE_LIBRARY")
        get_property(configurations TARGET ${target} PROPERTY IMPORTED_CONFIGURATIONS)
        list(TRANSFORM configurations TOUPPER)
        set(locations "${configurations}")
        list(TRANSFORM locations PREPEND "IMPORTED_LOCATION_")
        get_property(unqualified TARGET ${target} PROPERTY IMPORTED_LOCATION SET)
        if(unqualified)
            list(APPEND locations IMPORTED_LOCATION)
        endif()
        if(NOT locations)
            message(FATAL_ERROR "${target} has no imported library location")
        endif()
        foreach(property IN LISTS locations)
            get_property(library TARGET ${target} PROPERTY ${property})
            require_relocated_path("${prefix}" "${library}" file "${target} ${property}")
        endforeach()
    endif()
    foreach(property IN ITEMS INTERFACE_INCLUDE_DIRECTORIES INTERFACE_SYSTEM_INCLUDE_DIRECTORIES INTERFACE_LINK_DIRECTORIES)
        get_property(directories TARGET ${target} PROPERTY ${property})
        foreach(directory IN LISTS directories)
            require_relocated_path("${prefix}" "${directory}" directory "${target} ${property}")
        endforeach()
    endforeach()
endfunction()

# --- [TESTS] ----------------------------------------------------------------------------

function(test_consumer package)
    cmake_parse_arguments(PARSE_ARGN consumer "" "" "HOST_DEPENDENCIES")

    # --- [HOST_DEPENDENCIES]

    set(host_dependencies "")
    if(DEFINED consumer_HOST_DEPENDENCIES)
        set(host_dependencies "${consumer_HOST_DEPENDENCIES}")
    endif()

    # --- [IMPORTS]

    file(REAL_PATH "${CMAKE_PREFIX_PATH}" prefix)
    set(CMAKE_PREFIX_PATH "${prefix}")
    get_property(existing DIRECTORY PROPERTY IMPORTED_TARGETS)
    find_package(${package} CONFIG REQUIRED NO_CMAKE_FIND_ROOT_PATH)
    require_relocated_path("${prefix}" "${${package}_CONFIG}" file "${package} config")
    set(imported ${package}::${package})
    get_property(targets DIRECTORY PROPERTY IMPORTED_TARGETS)
    if(NOT imported IN_LIST targets OR imported IN_LIST existing)
        message(FATAL_ERROR "${${package}_CONFIG} must import ${imported} from the relocated installation")
    endif()
    get_property(type TARGET ${imported} PROPERTY TYPE)
    if(NOT type STREQUAL "SHARED_LIBRARY")
        message(FATAL_ERROR "${imported} must be a shared library\ntype: ${type}")
    endif()
    file(GLOB_RECURSE configs "${prefix}/*Config.cmake")
    list(TRANSFORM configs REPLACE "^.*/([^/]+)Config[.]cmake$" "\\1")
    foreach(dependency IN LISTS configs)
        find_package(${dependency} CONFIG REQUIRED PATHS "${prefix}" NO_DEFAULT_PATH NO_CMAKE_FIND_ROOT_PATH)
    endforeach()
    get_property(targets DIRECTORY PROPERTY IMPORTED_TARGETS)
    foreach(target IN LISTS targets)
        if(NOT target IN_LIST existing)
            require_relocated_target("${prefix}" "${target}")
        endif()
    endforeach()

    # --- [HEADERS]

    set(include_root "${prefix}/include")
    require_relocated_path("${prefix}" "${include_root}" directory "${package} include directory")
    get_property(sets TARGET ${imported} PROPERTY INTERFACE_HEADER_SETS)
    set(inventory "")
    foreach(set IN LISTS sets)
        get_property(bases TARGET ${imported} PROPERTY HEADER_DIRS_${set})
        foreach(base IN LISTS bases)
            require_relocated_path("${include_root}" "${base}" directory "${imported} ${set} base directory")
        endforeach()
        get_property(artifacts TARGET ${imported} PROPERTY HEADER_SET_${set})
        foreach(artifact IN LISTS artifacts)
            require_relocated_path("${include_root}" "${artifact}" file "${imported} ${set}")
            cmake_path(NORMAL_PATH artifact OUTPUT_VARIABLE normalized)
            set(relative "")
            foreach(base IN LISTS bases)
                cmake_path(NORMAL_PATH base)
                cmake_path(IS_PREFIX base "${normalized}" contained)
                if(contained)
                    cmake_path(RELATIVE_PATH normalized BASE_DIRECTORY "${base}" OUTPUT_VARIABLE relative)
                    break()
                endif()
            endforeach()
            if(relative STREQUAL "")
                message(FATAL_ERROR "${imported} ${set} file has no exported base directory\npath: ${artifact}\nbases: ${bases}")
            endif()
            cmake_path(RELATIVE_PATH normalized BASE_DIRECTORY "${include_root}" OUTPUT_VARIABLE installed)
            if(NOT installed STREQUAL relative)
                message(FATAL_ERROR "${imported} ${set} file has a different include path\nfile set: ${relative}\ninstalled: ${installed}")
            endif()
            file(SHA256 "${artifact}" hash)
            list(APPEND inventory "${set} ${relative} ${hash}")
        endforeach()
    endforeach()
    file(STRINGS "${expected_includes}" expected ENCODING UTF-8)
    require_inventory("${imported} header sets" "${expected}" "${inventory}")

    set(headers "")
    set(digest_header "")
    foreach(entry IN LISTS expected)
        if(entry MATCHES "^interface_digest (.+) [0-9a-f]+$")
            set(digest_header "${CMAKE_MATCH_1}")
        elseif(entry MATCHES "^[^ ]+ (.+\\.h) [0-9a-f]+$")
            list(APPEND headers "${CMAKE_MATCH_1}")
        endif()
    endforeach()
    if(NOT headers)
        message(FATAL_ERROR "${expected_includes} has no public HEADERS for ${imported}")
    endif()

    list(TRANSFORM expected REPLACE "^[^ ]+ (.+) [0-9a-f]+$" "\\1")
    list(REMOVE_DUPLICATES expected)
    set(roots ${expected})
    list(FILTER roots INCLUDE REGEX "/")
    list(TRANSFORM roots REPLACE "^([^/]+)/.+$" "${include_root}/\\1/*")
    list(REMOVE_DUPLICATES roots)
    file(GLOB installed LIST_DIRECTORIES FALSE RELATIVE "${include_root}" "${include_root}/*")
    if(roots)
        file(GLOB_RECURSE installed_trees RELATIVE "${include_root}" ${roots})
        list(APPEND installed ${installed_trees})
    endif()
    require_inventory("${package} installed include files" "${expected}" "${installed}")

    # --- [INTERFACE_DIGEST]

    set(installed ${headers})
    list(TRANSFORM installed PREPEND "${include_root}/")
    execute_process(
        COMMAND "${CMAKE_COMMAND}" "-Dinterface_root=${include_root}" "-Dinterface_headers=${installed}" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../../../../.config/cmake/digest.cmake"
        OUTPUT_VARIABLE digest
        OUTPUT_STRIP_TRAILING_WHITESPACE
        COMMAND_ERROR_IS_FATAL ANY
    )
    string(REGEX REPLACE "^[^-]+-" "" name "${package}")
    string(MAKE_C_IDENTIFIER "${name}_interface_digest" constant)

    # --- [COMPILATION]

    set(includes ${headers})
    list(TRANSFORM includes REPLACE "^(.+)$" "#include <\\1>")
    list(JOIN includes "\n" declarations)
    set(api "${CMAKE_CURRENT_BINARY_DIR}/public_api.h")
    file(CONFIGURE OUTPUT "${api}" CONTENT "${declarations}\n" @ONLY)

    add_library(public_headers OBJECT)
    set_target_properties(
        public_headers
        PROPERTIES NO_SYSTEM_FROM_IMPORTED ON DISABLE_PRECOMPILE_HEADERS ON UNITY_BUILD OFF
    )
    target_link_libraries(public_headers PRIVATE ${imported})
    target_compile_options(public_headers PRIVATE -Wpadded)
    string(
        CONCAT digest_assertion
        "#include \"public_api.h\"\n#include <${digest_header}>\n"
        "static_assert(${constant} == 0x${digest}ULL, \"${package} interface digest differs from producer headers\");\n"
    )
    set(sources "")
    foreach(extension IN ITEMS c cpp)
        set(aggregate "${CMAKE_CURRENT_BINARY_DIR}/public_api.${extension}")
        file(CONFIGURE OUTPUT "${aggregate}" CONTENT "${digest_assertion}" @ONLY)
        set_property(SOURCE "${aggregate}" PROPERTY COMPILE_OPTIONS -Xclang -fdump-record-layouts-complete)
        list(APPEND sources "${aggregate}")
        foreach(header IN LISTS headers)
            set(source "${CMAKE_CURRENT_BINARY_DIR}/headers/${header}.${extension}")
            file(CONFIGURE OUTPUT "${source}" CONTENT "#include <${header}>\n#include <${header}>\n" @ONLY)
            list(APPEND sources "${source}")
        endforeach()
    endforeach()
    target_sources(public_headers PRIVATE ${sources})

    # --- [EXPORTS]

    set(sdk "${CMAKE_OSX_SYSROOT}")
    if(NOT IS_ABSOLUTE "${sdk}")
        set(sdk_options "")
        if(sdk)
            set(sdk_options --sdk "${sdk}")
        endif()
        execute_process(COMMAND xcrun ${sdk_options} --show-sdk-path OUTPUT_VARIABLE sdk OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    endif()
    list(JOIN TOOLCHAIN_SANITIZERS "," sanitizers)
    set_property(TARGET public_headers PROPERTY EXPORT_COMPILE_COMMANDS ON)
    add_test(
        NAME exports
        COMMAND
            "${CMAKE_COMMAND}" "-Dlibrary=$<TARGET_FILE:${imported}>" "-Dprefix=${prefix}" "-Dcompiler=${CMAKE_C_COMPILER}" "-Dsdk=${sdk}" "-Dsanitizers=${sanitizers}" "-Dapi=${api}"
            "-Dhost_dependencies=${host_dependencies}" "-Dcompile_commands=${CMAKE_BINARY_DIR}/compile_commands.json" "-Dconsumer_objects=$<PATH:NORMAL_PATH,$<TARGET_OBJECTS:public_headers>>" -P
            "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/exports.cmake"
    )
endfunction()

function(test_client package source)
    cmake_parse_arguments(PARSE_ARGN client "" "" "FRAMEWORKS;LINK_OPTIONS")
    file(REAL_PATH "${CMAKE_PREFIX_PATH}" prefix)
    file(GLOB libraries "${prefix}/lib/*.dylib")
    foreach(library IN LISTS libraries)
        if(IS_SYMLINK "${library}")
            list(REMOVE_ITEM libraries "${library}")
        endif()
    endforeach()
    cmake_path(GET source EXTENSION LAST_ONLY language)
    set(extensions "${language}")
    if(language STREQUAL ".c")
        list(APPEND extensions .cpp)
    endif()
    foreach(extension IN LISTS extensions)
        string(REPLACE "." "client_" target "${extension}")
        set(unit "${CMAKE_CURRENT_BINARY_DIR}/client${extension}")
        configure_file("${source}" "${unit}" COPYONLY)
        add_executable(${target} "${unit}")
        target_link_libraries(${target} PRIVATE ${package}::${package})
        target_link_options(${target} PRIVATE ${client_LINK_OPTIONS})
        target_frameworks(${target} PRIVATE ${client_FRAMEWORKS})
        add_test(
            NAME ${target}
            COMMAND "${CMAKE_COMMAND}" "-Dclient=$<TARGET_FILE:${target}>" "-Dlibraries=${libraries}" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/client.cmake"
        )
        set_tests_properties(${target} PROPERTIES TIMEOUT 120 ENVIRONMENT_MODIFICATION "DYLD_LIBRARY_PATH=unset:;DYLD_FALLBACK_LIBRARY_PATH=unset:;DYLD_INSERT_LIBRARIES=unset:")
    endforeach()
endfunction()
