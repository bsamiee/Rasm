cmake_policy(VERSION 4.5)

# --- [RESULTS] --------------------------------------------------------------------------

find_path(rhino_sdk_cpp_INCLUDE_DIR NAMES rhinoSdk.h PATHS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES inc NO_DEFAULT_PATH NO_CACHE)
find_file(rhino_sdk_cpp_VERSION_HEADER NAMES Version.h PATHS ENV RHINO_SDK_CPP_ROOT NO_DEFAULT_PATH NO_CACHE)
foreach(library IN ITEMS RhCore OpenNURBS RhMaterialEditor)
    find_file(rhino_sdk_cpp_${library}_IMPLIB NAMES ${library}.tbd PATHS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES lib NO_DEFAULT_PATH NO_CACHE)
endforeach()
foreach(settings IN ITEMS Base Debug Release)
    find_file(rhino_sdk_cpp_${settings}_XCCONFIG NAMES ${settings}.xcconfig PATHS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES XCConfig NO_DEFAULT_PATH NO_CACHE)
endforeach()
include(FindPackageHandleStandardArgs)
find_package_handle_standard_args(
    rhino_sdk_cpp
    REQUIRED_VARS
        rhino_sdk_cpp_INCLUDE_DIR
        rhino_sdk_cpp_VERSION_HEADER
        rhino_sdk_cpp_RhCore_IMPLIB
        rhino_sdk_cpp_OpenNURBS_IMPLIB
        rhino_sdk_cpp_RhMaterialEditor_IMPLIB
        rhino_sdk_cpp_Base_XCCONFIG
        rhino_sdk_cpp_Debug_XCCONFIG
        rhino_sdk_cpp_Release_XCCONFIG
    VERSION_VAR rhino_sdk_cpp_VERSION
    HANDLE_VERSION_RANGE
)

# --- [TARGETS] --------------------------------------------------------------------------

if(NOT rhino_sdk_cpp_FOUND OR TARGET rhino_sdk_cpp::RhCore)
    return()
endif()
set_property(
    DIRECTORY
    APPEND
    PROPERTY CMAKE_CONFIGURE_DEPENDS "${rhino_sdk_cpp_VERSION_HEADER}" "${rhino_sdk_cpp_Base_XCCONFIG}" "${rhino_sdk_cpp_Debug_XCCONFIG}" "${rhino_sdk_cpp_Release_XCCONFIG}"
)
block(SCOPE_FOR VARIABLES)
    foreach(settings IN ITEMS Base Debug Release)
        file(STRINGS "${rhino_sdk_cpp_${settings}_XCCONFIG}" rows REGEX "^(CLANG_ENABLE_OBJC_ARC|GCC_PREPROCESSOR_DEFINITIONS|OTHER_CFLAGS) *=")
        foreach(row IN LISTS rows)
            if(row MATCHES "^([A-Z_]+) *= *(.*)$")
                separate_arguments(rhino_sdk_cpp_${settings}_${CMAKE_MATCH_1} UNIX_COMMAND "${CMAKE_MATCH_2}")
                list(REMOVE_ITEM rhino_sdk_cpp_${settings}_${CMAKE_MATCH_1} "$(inherited)")
            endif()
        endforeach()
    endforeach()
    list(FILTER rhino_sdk_cpp_Base_OTHER_CFLAGS EXCLUDE REGEX "^-W")
    foreach(library IN ITEMS RhCore OpenNURBS RhMaterialEditor)
        add_library(rhino_sdk_cpp::${library} SHARED IMPORTED)
        set_property(TARGET rhino_sdk_cpp::${library} PROPERTY IMPORTED_IMPLIB "${rhino_sdk_cpp_${library}_IMPLIB}")
    endforeach()
    target_include_directories(rhino_sdk_cpp::RhCore INTERFACE "${rhino_sdk_cpp_INCLUDE_DIR}")
    target_compile_definitions(
        rhino_sdk_cpp::RhCore
        INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:$<IF:$<CONFIG:Debug>,${rhino_sdk_cpp_Debug_GCC_PREPROCESSOR_DEFINITIONS},${rhino_sdk_cpp_Release_GCC_PREPROCESSOR_DEFINITIONS}>>"
    )
    target_compile_options(
        rhino_sdk_cpp::RhCore
        INTERFACE
            "$<$<COMPILE_LANGUAGE:OBJCXX>:$<$<BOOL:${rhino_sdk_cpp_Base_CLANG_ENABLE_OBJC_ARC}>:-fobjc-arc>;${rhino_sdk_cpp_Base_OTHER_CFLAGS};-fmacro-prefix-map=$ENV{RHINO_SDK_CPP_ROOT}=rhino_sdk_cpp>"
    )
    foreach(header IN ITEMS rhinoSdkStdafxPreamble.h rhinoSdk.h RhRdkHeaders.h rhinoSdkChecks.h)
        target_precompile_headers(rhino_sdk_cpp::RhCore INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:<${header}$<ANGLE-R>>")
        target_compile_options(rhino_sdk_cpp::RhCore INTERFACE "$<$<AND:$<COMPILE_LANGUAGE:OBJCXX>,$<BOOL:$<TARGET_PROPERTY:DISABLE_PRECOMPILE_HEADERS>>>:-include${header}>")
    endforeach()
    target_link_options(rhino_sdk_cpp::RhCore INTERFACE -fobjc-link-runtime)
    target_link_libraries(rhino_sdk_cpp::RhCore INTERFACE rhino_sdk_cpp::OpenNURBS)
    target_link_libraries(rhino_sdk_cpp::RhMaterialEditor INTERFACE rhino_sdk_cpp::RhCore)
endblock()
