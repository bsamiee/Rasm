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
        -Wnull-dereference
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
        "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc;-Warc-repeated-use-of-weak;-Wobjc-missing-super-calls;-Wimplicit-retain-self;-Wexplicit-ownership-type;-Wstrict-selector-match;-Wundeclared-selector;-Wcompletion-handler>"
    )
    set(folders "${CMAKE_CURRENT_SOURCE_DIR}")
    while(folders)
        list(POP_FRONT folders folder)
        get_directory_property(nested DIRECTORY "${folder}" SUBDIRECTORIES)
        get_directory_property(targets DIRECTORY "${folder}" BUILDSYSTEM_TARGETS)
        list(APPEND folders ${nested})
        set_property(TARGET ${targets} APPEND PROPERTY COMPILE_OPTIONS ${compile})
        set_property(TARGET ${targets} APPEND PROPERTY INTERFACE_COMPILE_OPTIONS "$<BUILD_LOCAL_INTERFACE:${compile}>")
        set_property(TARGET ${targets} APPEND PROPERTY LINK_OPTIONS "$<$<AND:$<PLATFORM_ID:Darwin>,$<STREQUAL:$<TARGET_PROPERTY:TYPE>,SHARED_LIBRARY>>:LINKER:-exported_symbol,_rasm_*>")
    endwhile()
endfunction()
cmake_language(DEFER CALL set_member_options)

# --- [CPACK] ----------------------------------------------------------------------------

if(NOT DEFINED PROJECT_VERSION)
    return()
endif()

# --- [PACKAGE_METADATA]

set(CPACK_PACKAGE_NAME "${PROJECT_NAME}")
set(CPACK_PACKAGE_VERSION "${PROJECT_VERSION}")
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "${PROJECT_DESCRIPTION}")
set(CPACK_PACKAGE_HOMEPAGE_URL "${PROJECT_HOMEPAGE_URL}")
set(CPACK_SYSTEM_NAME "${CMAKE_SYSTEM_NAME}-${CMAKE_SYSTEM_PROCESSOR}")

# --- [PACKAGE_GENERATION]

set(CPACK_INSTALL_CMAKE_PROJECTS "${PROJECT_BINARY_DIR};${PROJECT_NAME};ALL;/")
set(CPACK_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackConfig.cmake")
set(CPACK_SOURCE_OUTPUT_CONFIG_FILE "${PROJECT_BINARY_DIR}/CPackSourceConfig.cmake")
include(CPack)
