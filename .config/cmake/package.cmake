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
    set(link "$<$<LINK_LANGUAGE:OBJCXX>:-fobjc-link-runtime>" "$<$<AND:$<PLATFORM_ID:Darwin>,$<STREQUAL:$<TARGET_PROPERTY:TYPE>,SHARED_LIBRARY>>:LINKER:-exported_symbol,_rasm_*>")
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
    set_property(TARGET ${targets} APPEND PROPERTY COMPILE_OPTIONS ${compile})
    set_property(TARGET ${targets} APPEND PROPERTY LINK_OPTIONS ${link})
    foreach(target IN LISTS targets)
        get_property(type TARGET ${target} PROPERTY TYPE)
        get_property(sources TARGET ${target} PROPERTY SOURCES)
        get_property(exported TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
        if(type STREQUAL SHARED_LIBRARY AND exported AND DEFINED PROJECT_VERSION)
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
            list(GET headers 0 header)
            get_property(language SOURCE "${header}" PROPERTY LANGUAGE)
            if(NOT language)
                set_property(SOURCE ${headers} PROPERTY LANGUAGE ${native})
            endif()
            list(APPEND sources ${headers})
            target_sources(${unit} PRIVATE FILE_SET units_${set} TYPE SOURCES BASE_DIRS ${bases} FILES ${headers})
            set_property(
                FILE_SET units_${set}
                TARGET ${unit}
                PROPERTY COMPILE_OPTIONS "$<$<COMPILE_LANGUAGE:C>:-xc-header>" "$<$<COMPILE_LANGUAGE:CXX>:-xc++-header>" "$<$<COMPILE_LANGUAGE:OBJCXX>:-xobjective-c++-header>" -Xclang -emit-obj
            )
        endforeach()
        set_property(SOURCE ${sources} APPEND PROPERTY OBJECT_DEPENDS "${tidy}" ${configuration})
    endforeach()
    if(packaged)
        set_property(TARGET ${packaged} APPEND PROPERTY INTERFACE_COMPILE_FEATURES c_std_${CMAKE_C_STANDARD})
        set_target_properties(${packaged} PROPERTIES MACHO_COMPATIBILITY_VERSION "${PROJECT_VERSION}" MACHO_CURRENT_VERSION "${PROJECT_VERSION}")
        install(TARGETS ${packaged} EXPORT ${PROJECT_NAME} FILE_SET HEADERS)
        install(PACKAGE_INFO ${PROJECT_NAME} EXPORT ${PROJECT_NAME})
        install(SBOM ${PROJECT_NAME} EXPORTS ${PROJECT_NAME})
    endif()
endfunction()
cmake_language(DEFER CALL set_member_options)

# --- [PACKAGE] --------------------------------------------------------------------------

if(NOT DEFINED PROJECT_VERSION)
    return()
endif()

# --- [INTERFACE_DIGEST]

include("${CMAKE_CURRENT_LIST_DIR}/digest.cmake")
set_property(SOURCE ${headers} PROPERTY LANGUAGE C)

# --- [PACKAGE_METADATA]

set(${PROJECT_NAME}_HOMEPAGE_URL "${CMAKE_PROJECT_HOMEPAGE_URL}")
set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
set(CPACK_PACKAGE_NAME "${PROJECT_NAME}")
set(CPACK_PACKAGE_VERSION "${PROJECT_VERSION}")
set(CPACK_SYSTEM_NAME "${CMAKE_SYSTEM_NAME}-${CMAKE_SYSTEM_PROCESSOR}")

# --- [PACKAGE_GENERATION]

set(CPACK_GENERATOR TXZ)
set(CPACK_STRIP_FILES TRUE)
set(CPACK_INSTALL_CMAKE_PROJECTS "${PROJECT_BINARY_DIR};${PROJECT_NAME};ALL;/")
set(CPACK_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackConfig.cmake")
set(CPACK_SOURCE_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackSourceConfig.cmake")
include(CPack)
