# --- [OPTIONS] --------------------------------------------------------------------------

function(set_member_options)
    set(compile
        -Wall
        -Wextra
        -Wpedantic
        -Wshadow-all
        -Wconversion
        -Wdouble-promotion
        -Wold-style-cast
        -Wcast-align
        -Wcast-qual
        -Wnon-virtual-dtor
        -Wformat=2
        -Wimplicit-fallthrough
        -Wthread-safety
        -Wextra-semi
        -Wcomma
        -Wundef
        -Wcovered-switch-default
        -Wswitch-enum
        -Wmissing-noreturn
        -Wmissing-prototypes
        -Wmissing-variable-declarations
        -Wunused-member-function
        -Wunused-template
        -Wunreachable-code-aggressive
        -Wloop-analysis
        -Wsuggest-override
        -Winconsistent-missing-destructor-override
        -Wdeprecated
        -Wexit-time-destructors
        -Wglobal-constructors
        -Wcast-function-type-strict
        -Wassign-enum
        -Wnullable-to-nonnull-conversion
        -Wunsafe-buffer-usage
        -Wfunction-effects
        -Wperf-constraint-implies-noexcept
        "$<$<AND:$<COMPILE_LANG_AND_ID:CXX,Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,23>>:-Wlifetime-safety>"
        "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc;-Warc-repeated-use-of-weak;-Wimplicit-retain-self;-Wexplicit-ownership-type;-Wstrict-selector-match;-Wundeclared-selector;-Wcompletion-handler>"
    )
    set(interfaced
        OBJECT_LIBRARY
        STATIC_LIBRARY
        SHARED_LIBRARY
        INTERFACE_LIBRARY
        EXECUTABLE
    )
    set(privates ${interfaced} MODULE_LIBRARY)
    set(loaded SHARED_LIBRARY MODULE_LIBRARY)
    if(APPLE AND NOT CMAKE_CXX_CLANG_TIDY)
        execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=dsymutil OUTPUT_VARIABLE dsymutil OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    endif()
    set(folders "${CMAKE_CURRENT_SOURCE_DIR}")
    set(symbolized "")
    while(folders)
        list(POP_FRONT folders folder)
        get_directory_property(nested DIRECTORY "${folder}" SUBDIRECTORIES)
        get_directory_property(targets DIRECTORY "${folder}" BUILDSYSTEM_TARGETS)
        list(APPEND folders ${nested})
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
            get_target_property(type ${target} TYPE)
            get_target_property(interface ${target} VERIFY_INTERFACE_HEADER_SETS)
            get_target_property(private ${target} VERIFY_PRIVATE_HEADER_SETS)
            set(verifications "")
            if(interface AND type IN_LIST interfaced)
                list(APPEND verifications ${target}_verify_interface_header_sets)
            endif()
            if(private AND type IN_LIST privates)
                list(APPEND verifications ${target}_verify_private_header_sets)
            endif()
            if(verifications)
                add_custom_target(${target}_verify_header_sets ALL)
                add_dependencies(${target}_verify_header_sets ${verifications})
                set_property(TARGET ${target} APPEND PROPERTY COMPILE_OPTIONS "$<$<COMPILE_LANGUAGE:C>:-Wno-nullability-extension>")
                set_property(TARGET ${target} APPEND PROPERTY INTERFACE_COMPILE_OPTIONS "$<BUILD_LOCAL_INTERFACE:$<$<COMPILE_LANGUAGE:C>:-Wno-nullability-extension>>")
            endif()
            if(dsymutil AND type IN_LIST loaded AND folder STREQUAL CMAKE_CURRENT_SOURCE_DIR)
                add_custom_command(
                    TARGET ${target}
                    POST_BUILD
                    COMMAND "${CMAKE_COMMAND}" -E rm -rf "$<TARGET_FILE:${target}>.dSYM"
                    COMMAND "${dsymutil}" "$<TARGET_FILE:${target}>"
                    VERBATIM
                )
                list(APPEND symbolized "$<TARGET_FILE:${target}>.dSYM")
                set_property(TARGET ${target} APPEND PROPERTY ADDITIONAL_CLEAN_FILES "$<TARGET_FILE:${target}>.dSYM")
            endif()
            set(checked "")
            foreach(language IN ITEMS C CXX OBJC OBJCXX)
                get_target_property(launcher ${target} ${language}_CLANG_TIDY)
                if(launcher)
                    list(GET launcher 0 program)
                    unset(tidy)
                    find_program(tidy NAMES "${program}" NO_CACHE REQUIRED)
                    list(FILTER launcher INCLUDE REGEX "^--config-file=")
                    list(TRANSFORM launcher REPLACE "^--config-file=" "")
                    list(APPEND checked "${tidy}" ${launcher})
                endif()
            endforeach()
            get_target_property(sources ${target} SOURCES)
            if(checked AND sources)
                list(REMOVE_DUPLICATES checked)
                list(FILTER sources EXCLUDE REGEX "^\\$<")
                foreach(source IN LISTS sources)
                    cmake_path(ABSOLUTE_PATH source BASE_DIRECTORY "${folder}")
                    set_property(SOURCE "${source}" TARGET_DIRECTORY ${target} APPEND PROPERTY OBJECT_DEPENDS ${checked})
                endforeach()
            endif()
        endforeach()
    endwhile()
    if(DEFINED CPACK_DEBUG_SYMBOLS)
        file(GENERATE OUTPUT "${CPACK_DEBUG_SYMBOLS}" CONTENT "$<JOIN:${symbolized},\n>\n")
    endif()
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
foreach(component IN ITEMS MAJOR MINOR PATCH)
    set(CPACK_PACKAGE_VERSION_${component} "${PROJECT_VERSION_${component}}")
endforeach()
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "${PROJECT_DESCRIPTION}")
set(CPACK_PACKAGE_HOMEPAGE_URL "${PROJECT_HOMEPAGE_URL}")
set(CPACK_SYSTEM_NAME "${CMAKE_SYSTEM_NAME}-${CMAKE_SYSTEM_PROCESSOR}")

# --- [PACKAGE_GENERATION]

set(CPACK_STRIP_FILES TRUE)
set(CPACK_INSTALL_CMAKE_PROJECTS "${PROJECT_BINARY_DIR};${PROJECT_NAME};ALL;/")
set(CPACK_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackConfig.cmake")
set(CPACK_SOURCE_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackSourceConfig.cmake")
set(CPACK_DEBUG_SYMBOLS "${PROJECT_BINARY_DIR}/symbols.txt")
set(CPACK_POST_BUILD_SCRIPTS "${CMAKE_CURRENT_LIST_DIR}/symbols.cmake")
include(CPack)
