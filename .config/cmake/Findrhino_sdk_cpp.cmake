cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)

# --- [DISCOVERY] ------------------------------------------------------------------------

include(FindPackageHandleStandardArgs)
set(rhino_sdk_cpp_PRECOMPILE_HEADERS rhinoSdkStdafxPreamble.h rhinoSdk.h RhRdkHeaders.h rhinoSdkChecks.h)
block(SCOPE_FOR VARIABLES)
    set(search
        PATHS
        ENV
        RHINO_SDK_CPP_ROOT
        NO_DEFAULT_PATH
        NO_CACHE
    )
    find_path(rhino_sdk_cpp_INCLUDE_DIR NAMES rhinoSdk.h PATH_SUFFIXES inc ${search})
    find_path(rhino_sdk_cpp_OpenNURBS_INCLUDE_DIR NAMES opennurbs.h PATH_SUFFIXES openNURBS ${search})
    find_file(rhino_sdk_cpp_VERSION_HEADER NAMES Version.h ${search})
    set(required rhino_sdk_cpp_INCLUDE_DIR rhino_sdk_cpp_OpenNURBS_INCLUDE_DIR rhino_sdk_cpp_VERSION_HEADER)
    set(libraries RhCore OpenNURBS RhMaterialEditor)
    foreach(library IN LISTS libraries ITEMS RhCommon)
        find_file(rhino_sdk_cpp_${library}_IMPLIB NAMES ${library}.tbd PATH_SUFFIXES lib ${search})
        list(APPEND required rhino_sdk_cpp_${library}_IMPLIB)
    endforeach()
    set(configurations Base Debug Release)
    foreach(settings IN LISTS configurations)
        find_file(rhino_sdk_cpp_${settings}_XCCONFIG NAMES ${settings}.xcconfig PATH_SUFFIXES XCConfig ${search})
        list(APPEND required rhino_sdk_cpp_${settings}_XCCONFIG)
    endforeach()

    set(rhino_sdk_cpp_VERSION "")
    if(rhino_sdk_cpp_VERSION_HEADER)
        file(STRINGS "${rhino_sdk_cpp_VERSION_HEADER}" version REGEX "^#define VERSION_WITH_PERIODS +([0-9.]+)")
        set(rhino_sdk_cpp_VERSION "${CMAKE_MATCH_1}")
    endif()
    find_package_handle_standard_args(rhino_sdk_cpp REQUIRED_VARS ${required} VERSION_VAR rhino_sdk_cpp_VERSION HANDLE_VERSION_RANGE)
    foreach(result IN LISTS required ITEMS rhino_sdk_cpp_FOUND RHINO_SDK_CPP_FOUND rhino_sdk_cpp_VERSION)
        set(${result} "${${result}}" PARENT_SCOPE)
    endforeach()
    if(NOT rhino_sdk_cpp_FOUND OR TARGET rhino_sdk_cpp::RhCore)
        return()
    endif()

    # --- [TARGETS] ----------------------------------------------------------------------

    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${rhino_sdk_cpp_VERSION_HEADER}")
    set(keys OTHER_CFLAGS GCC_PREPROCESSOR_DEFINITIONS GCC_PREPROCESSOR_DEFINITIONS)
    foreach(settings key IN ZIP_LISTS configurations keys)
        set(path "${rhino_sdk_cpp_${settings}_XCCONFIG}")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${path}")
        file(STRINGS "${path}" row REGEX "^${key} *= *(.*)$")
        separate_arguments(${settings} UNIX_COMMAND "${CMAKE_MATCH_1}")
        list(REMOVE_ITEM ${settings} "$(inherited)")
    endforeach()
    list(FILTER Base EXCLUDE REGEX "^-W")
    foreach(library IN LISTS libraries)
        add_library(rhino_sdk_cpp::${library} INTERFACE IMPORTED)
        target_link_libraries(rhino_sdk_cpp::${library} INTERFACE "${rhino_sdk_cpp_${library}_IMPLIB}")
    endforeach()
    add_library(rhino_sdk_cpp::RhCommon INTERFACE IMPORTED)
    target_link_libraries(rhino_sdk_cpp::RhCommon INTERFACE "$<LINK_LIBRARY:WEAK_LIBRARY,${rhino_sdk_cpp_RhCommon_IMPLIB}>")
    set_property(TARGET rhino_sdk_cpp::RhCore PROPERTY SDK_VERSION "${rhino_sdk_cpp_VERSION}")
    target_include_directories(rhino_sdk_cpp::RhCore INTERFACE "${rhino_sdk_cpp_INCLUDE_DIR}")
    target_include_directories(rhino_sdk_cpp::OpenNURBS INTERFACE "${rhino_sdk_cpp_OpenNURBS_INCLUDE_DIR}")
    target_compile_definitions(rhino_sdk_cpp::RhCore INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:$<IF:$<CONFIG:Debug>,${Debug},${Release}>>")
    list(TRANSFORM rhino_sdk_cpp_PRECOMPILE_HEADERS PREPEND "-include" OUTPUT_VARIABLE includes)
    set(pch "$<OR:$<BOOL:$<TARGET_PROPERTY:PRECOMPILE_HEADERS>>,$<BOOL:$<TARGET_PROPERTY:PRECOMPILE_HEADERS_REUSE_FROM>>>")
    target_compile_options(
        rhino_sdk_cpp::RhCore
        INTERFACE
            "$<$<COMPILE_LANGUAGE:OBJCXX>:${Base};-ffile-prefix-map=$ENV{RHINO_SDK_CPP_ROOT}=rhino_sdk_cpp>"
            "$<$<COMPILE_LANGUAGE:OBJCXX>:$<IF:$<AND:${pch},$<NOT:$<BOOL:$<TARGET_PROPERTY:DISABLE_PRECOMPILE_HEADERS>>>>,-fpch-validate-input-files-content,${includes}>>"
    )
    target_link_libraries(rhino_sdk_cpp::RhCore INTERFACE rhino_sdk_cpp::OpenNURBS)
    target_link_libraries(rhino_sdk_cpp::RhMaterialEditor INTERFACE rhino_sdk_cpp::RhCore)
endblock()
