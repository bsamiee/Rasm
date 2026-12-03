# --- [OPTIONS] --------------------------------------------------------------------------

function(set_member_options)
    set(compile
        -Weverything
        -Wno-c++98-compat-pedantic
        -Wno-nullability-extension
        -Wno-objc-missing-property-synthesis
        -Wno-padded
        -Wno-switch-default
        "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,23>>:-Wno-lifetime-safety-lifetimebound-violation>"
        -ferror-limit=0
        "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"
    )
    set(loaded SHARED_LIBRARY MODULE_LIBRARY)
    if(CMAKE_CXX_CLANG_TIDY)
        list(GET CMAKE_CXX_CLANG_TIDY 0 program)
        find_program(tidy NAMES "${program}" NO_CACHE REQUIRED)
        set(configuration ${CMAKE_CXX_CLANG_TIDY})
        list(FILTER configuration INCLUDE REGEX "^--config-file=")
        list(TRANSFORM configuration REPLACE "^--config-file=" "")
    elseif(APPLE)
        execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=dsymutil OUTPUT_VARIABLE dsymutil OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    endif()
    set(folders "${CMAKE_CURRENT_SOURCE_DIR}")
    while(folders)
        list(POP_FRONT folders folder)
        get_directory_property(nested DIRECTORY "${folder}" SUBDIRECTORIES)
        get_directory_property(targets DIRECTORY "${folder}" BUILDSYSTEM_TARGETS)
        list(APPEND folders ${nested})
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
        set_property(TARGET ${targets} APPEND PROPERTY INTERFACE_COMPILE_OPTIONS "$<BUILD_LOCAL_INTERFACE:${compile}>")
        set_property(
            TARGET ${targets}
            APPEND
            PROPERTY
                LINK_OPTIONS
                    "$<$<STREQUAL:$<TARGET_PROPERTY:TYPE>,SHARED_LIBRARY>:$<$<PLATFORM_ID:Darwin>:LINKER:-exported_symbol,_rasm_*>$<$<PLATFORM_ID:Linux>:LINKER:--version-script=${CMAKE_BINARY_DIR}/exports.map>>"
        )
        foreach(target IN LISTS targets)
            get_property(type TARGET ${target} PROPERTY TYPE)
            if(dsymutil AND type IN_LIST loaded AND folder STREQUAL CMAKE_CURRENT_SOURCE_DIR)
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
            get_property(sources TARGET ${target} PROPERTY SOURCES)
            list(FILTER sources EXCLUDE REGEX "^\\$<")
            set(languages "")
            foreach(source IN LISTS sources)
                get_property(language SOURCE "${source}" TARGET_DIRECTORY ${target} PROPERTY LANGUAGE)
                list(APPEND languages ${language})
                cmake_path(ABSOLUTE_PATH source BASE_DIRECTORY "${folder}")
                set_property(SOURCE "${source}" TARGET_DIRECTORY ${target} APPEND PROPERTY OBJECT_DEPENDS "${tidy}" ${configuration})
            endforeach()
            set(native CXX)
            foreach(candidate IN ITEMS C CXX OBJCXX)
                if(candidate IN_LIST languages)
                    set(native ${candidate})
                endif()
            endforeach()
            set(unit ${target})
            if(TARGET ${target}_headers)
                set(unit ${target}_headers)
            endif()
            get_property(sets TARGET ${target} PROPERTY HEADER_SETS)
            get_property(exported TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)
            list(APPEND sets ${exported})
            list(REMOVE_DUPLICATES sets)
            foreach(set IN LISTS sets)
                get_property(headers TARGET ${target} PROPERTY HEADER_SET_${set})
                get_property(bases TARGET ${target} PROPERTY HEADER_DIRS_${set})
                target_sources(${unit} PRIVATE FILE_SET units_${set} TYPE SOURCES BASE_DIRS ${bases} FILES ${headers})
                set_property(
                    FILE_SET units_${set}
                    TARGET ${unit}
                    PROPERTY COMPILE_OPTIONS "$<$<COMPILE_LANGUAGE:C>:-xc-header>" "$<$<COMPILE_LANGUAGE:CXX>:-xc++-header>" "$<$<COMPILE_LANGUAGE:OBJCXX>:-xobjective-c++-header>" -Xclang -emit-obj
                )
                foreach(header IN LISTS headers)
                    get_property(language SOURCE "${header}" TARGET_DIRECTORY ${target} PROPERTY LANGUAGE)
                    if(NOT language)
                        set_property(SOURCE "${header}" TARGET_DIRECTORY ${unit} PROPERTY LANGUAGE ${native})
                    endif()
                    set_property(SOURCE "${header}" TARGET_DIRECTORY ${unit} APPEND PROPERTY OBJECT_DEPENDS "${tidy}" ${configuration})
                endforeach()
            endforeach()
        endforeach()
    endwhile()
endfunction()
if(LINUX)
    file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/exports.map" CONTENT "{\n    global: rasm_*;\n    local: *;\n};\n" @ONLY)
endif()
cmake_language(DEFER CALL set_member_options)

# --- [CPACK] ----------------------------------------------------------------------------

if(NOT DEFINED PROJECT_VERSION)
    return()
endif()

# --- [PACKAGE_METADATA]

set(CPACK_PACKAGE_NAME "${PROJECT_NAME}")
set(CPACK_PACKAGE_VERSION "${PROJECT_VERSION}")
set(CPACK_SYSTEM_NAME "${CMAKE_SYSTEM_NAME}-${CMAKE_SYSTEM_PROCESSOR}")

# --- [PACKAGE_GENERATION]

set(CPACK_STRIP_FILES TRUE)
set(CPACK_INSTALL_CMAKE_PROJECTS "${PROJECT_BINARY_DIR};${PROJECT_NAME};ALL;/")
set(CPACK_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackConfig.cmake")
set(CPACK_SOURCE_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackSourceConfig.cmake")
include(CPack)
