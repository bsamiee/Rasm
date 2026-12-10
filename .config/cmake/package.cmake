include("${CMAKE_CURRENT_LIST_DIR}/digest.cmake")

# --- [OPTIONS] --------------------------------------------------------------------------

function(set_member_options)
    cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)
    set(compile
        -Weverything
        -Wno-c++98-compat-pedantic
        -Wno-nullability-extension
        -Wno-objc-missing-property-synthesis
        -Wno-padded
        -Wno-pre-c23-compat
        -Wno-switch-default
        "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,23>>:-Wno-lifetime-safety-lifetimebound-violation>"
        -ferror-limit=0
        "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"
    )
    set(link "$<$<LINK_LANGUAGE:OBJCXX>:-fobjc-link-runtime>")
    set(header_mode "$<$<COMPILE_LANGUAGE:C>:-xc-header>" "$<$<COMPILE_LANGUAGE:CXX>:-xc++-header>" "$<$<COMPILE_LANGUAGE:OBJCXX>:-xobjective-c++-header>" "SHELL:-Xclang -emit-obj")
    if(CMAKE_CXX_CLANG_TIDY)
        list(GET CMAKE_CXX_CLANG_TIDY 0 program)
        find_program(tidy NAMES "${program}" NO_CACHE REQUIRED)
        set(configuration ${CMAKE_CXX_CLANG_TIDY})
        list(FILTER configuration INCLUDE REGEX "^--config-file=")
        list(TRANSFORM configuration REPLACE "^--config-file=" "")
    elseif(APPLE)
        execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=dsymutil OUTPUT_VARIABLE dsymutil OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    endif()
    get_directory_property(targets BUILDSYSTEM_TARGETS)
    foreach(target IN LISTS targets)
        get_property(type TARGET ${target} PROPERTY TYPE)
        get_property(sets TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        if(tidy AND sets AND type STREQUAL INTERFACE_LIBRARY)
            add_library(${target}_headers OBJECT)
            target_link_libraries(${target}_headers PRIVATE ${target})
            list(APPEND targets ${target}_headers)
        endif()
    endforeach()
    set(packaged "")
    foreach(target IN LISTS targets)
        get_property(stated TARGET ${target} PROPERTY COMPILE_OPTIONS)
        set_property(TARGET ${target} PROPERTY COMPILE_OPTIONS ${compile} ${stated})
        get_property(stated TARGET ${target} PROPERTY LINK_OPTIONS)
        set_property(TARGET ${target} PROPERTY LINK_OPTIONS ${link} ${stated})
        get_property(type TARGET ${target} PROPERTY TYPE)
        get_property(sources TARGET ${target} PROPERTY SOURCES)
        get_property(exported TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        if(type STREQUAL SHARED_LIBRARY AND exported AND PROJECT_VERSION)
            list(APPEND packaged ${target})
        endif()
        if(dsymutil AND type STREQUAL SHARED_LIBRARY)
            add_custom_command(
                TARGET ${target}
                POST_BUILD
                COMMAND "${CMAKE_COMMAND}" -E rm -rf "$<TARGET_FILE:${target}>.dSYM"
                COMMAND "${dsymutil}" "$<TARGET_FILE:${target}>"
                VERBATIM
            )
            set_property(TARGET ${target} APPEND PROPERTY ADDITIONAL_CLEAN_FILES "$<TARGET_FILE:${target}>.dSYM")
        endif()
        if(NOT tidy)
            continue()
        endif()
        set(native CXX)
        foreach(source IN LISTS sources)
            get_property(language SOURCE "${source}" PROPERTY LANGUAGE)
            if(language STREQUAL OBJCXX)
                set(native OBJCXX)
            endif()
        endforeach()
        set(unit ${target})
        if(TARGET ${target}_headers)
            set(unit ${target}_headers)
        endif()
        get_property(sets TARGET ${target} PROPERTY HEADER_SETS)
        list(APPEND sets ${exported})
        list(REMOVE_DUPLICATES sets)
        foreach(set IN LISTS sets)
            get_property(headers TARGET ${target} PROPERTY HEADER_SET_${set})
            get_property(bases TARGET ${target} PROPERTY HEADER_DIRS_${set})
            set(declarations ${headers})
            list(FILTER declarations INCLUDE REGEX "\\.h$")
            set(definitions ${headers})
            list(FILTER definitions EXCLUDE REGEX "\\.h$")
            set_property(SOURCE ${declarations} PROPERTY LANGUAGE C)
            set_property(SOURCE ${definitions} PROPERTY LANGUAGE ${native})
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

    set(interface "")
    foreach(target IN LISTS packaged)
        get_property(declared TARGET ${target} PROPERTY HEADER_SET)
        list(APPEND interface ${declared})
    endforeach()
    set(cpp_root "${CMAKE_SOURCE_DIR}/libs/cpp")
    cmake_path(IS_PREFIX cpp_root "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE in_cpp)
    if(in_cpp)
        set(interface_root "${cpp_root}")
    endif()
    interface_digest(digest ${interface})
    string(MAKE_C_IDENTIFIER "${PROJECT_NAME}_INTERFACE_DIGEST" macro)
    string(TOUPPER "${macro}" macro)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${interface})
    foreach(target IN LISTS packaged)
        target_compile_definitions(${target} PUBLIC "${macro}=0x${digest}ULL")
        get_property(declared TARGET ${target} PROPERTY HEADER_SET)
        get_property(bases TARGET ${target} PROPERTY HEADER_DIRS)
        list(TRANSFORM bases PREPEND -I)
        execute_process(
            COMMAND "${CMAKE_C_COMPILER}" -extract-api -x c-header ${CMAKE_C${CMAKE_C_STANDARD}_STANDARD_COMPILE_OPTION} -ffreestanding ${bases} ${declared} -o -
            OUTPUT_VARIABLE api
            COMMAND_ERROR_IS_FATAL ANY
        )
        string(JSON symbols ARRAY_SPLIT "${api}" symbols)
        set(functions "")
        foreach(symbol IN LISTS symbols)
            string(JSON kind GET "${symbol}" kind identifier)
            if(kind STREQUAL "c.func")
                string(JSON name GET "${symbol}" names title)
                list(APPEND functions "${name}")
            endif()
        endforeach()
        set(exports "${CMAKE_CURRENT_BINARY_DIR}/${target}.exports")
        if(APPLE)
            list(TRANSFORM functions PREPEND _)
            list(JOIN functions "\n" listed)
            target_link_options(${target} PRIVATE "LINKER:-exported_symbols_list,${exports}")
        else()
            list(JOIN functions "; " listed)
            set(listed "{ global: ${listed}; local: *; };")
            target_link_options(${target} PRIVATE "LINKER:--version-script=${exports}")
        endif()
        file(CONFIGURE OUTPUT "${exports}" CONTENT "${listed}\n" @ONLY)
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${exports}")
    endforeach()

    # --- [PACKAGE_METADATA]

    set(${PROJECT_NAME}_HOMEPAGE_URL "${CMAKE_PROJECT_HOMEPAGE_URL}")
    set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
    set_property(TARGET ${packaged} APPEND PROPERTY INTERFACE_COMPILE_FEATURES c_std_${CMAKE_C_STANDARD})
    set_target_properties(${packaged} PROPERTIES MACHO_COMPATIBILITY_VERSION "${PROJECT_VERSION}" MACHO_CURRENT_VERSION "${PROJECT_VERSION}")
    install(TARGETS ${packaged} EXPORT ${PROJECT_NAME} FILE_SET HEADERS)
    install(PACKAGE_INFO ${PROJECT_NAME} EXPORT ${PROJECT_NAME})
    install(SBOM ${PROJECT_NAME} EXPORTS ${PROJECT_NAME})

    # --- [PACKAGE_GENERATION]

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
cmake_language(DEFER CALL set_member_options)
