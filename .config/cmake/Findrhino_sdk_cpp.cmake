cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)

# --- [DISCOVERY] ------------------------------------------------------------------------

# --- [HEADERS]

find_path(rhino_sdk_cpp_INCLUDE_DIR NAMES rhinoSdk.h PATHS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES inc NO_DEFAULT_PATH NO_CACHE)
find_path(rhino_sdk_cpp_OpenNURBS_INCLUDE_DIR NAMES opennurbs.h PATHS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES openNURBS NO_DEFAULT_PATH NO_CACHE)

# --- [LIBRARIES]

foreach(library IN ITEMS RhCore OpenNURBS RhMaterialEditor RhCommon)
    find_file(rhino_sdk_cpp_${library}_IMPLIB NAMES ${library}.tbd PATHS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES lib NO_DEFAULT_PATH NO_CACHE)
endforeach()

# --- [SETTINGS]

foreach(settings IN ITEMS Base Debug Release)
    find_file(rhino_sdk_cpp_${settings}_XCCONFIG NAMES ${settings}.xcconfig PATHS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES XCConfig NO_DEFAULT_PATH NO_CACHE)
endforeach()

# --- [VERSION]

find_file(rhino_sdk_cpp_VERSION_HEADER NAMES Version.h PATHS ENV RHINO_SDK_CPP_ROOT NO_DEFAULT_PATH NO_CACHE)
set(rhino_sdk_cpp_VERSION "")
if(rhino_sdk_cpp_VERSION_HEADER)
    file(STRINGS "${rhino_sdk_cpp_VERSION_HEADER}" rhino_sdk_cpp_VERSION REGEX "^#define VERSION_WITH_PERIODS ")
    string(REGEX REPLACE "^#define VERSION_WITH_PERIODS +" "" rhino_sdk_cpp_VERSION "${rhino_sdk_cpp_VERSION}")
endif()

# --- [RESULT] ---------------------------------------------------------------------------

include(FindPackageHandleStandardArgs)
find_package_handle_standard_args(
    rhino_sdk_cpp
    REQUIRED_VARS
        rhino_sdk_cpp_INCLUDE_DIR
        rhino_sdk_cpp_OpenNURBS_INCLUDE_DIR
        rhino_sdk_cpp_VERSION_HEADER
        rhino_sdk_cpp_RhCore_IMPLIB
        rhino_sdk_cpp_OpenNURBS_IMPLIB
        rhino_sdk_cpp_RhMaterialEditor_IMPLIB
        rhino_sdk_cpp_RhCommon_IMPLIB
        rhino_sdk_cpp_Base_XCCONFIG
        rhino_sdk_cpp_Debug_XCCONFIG
        rhino_sdk_cpp_Release_XCCONFIG
    VERSION_VAR rhino_sdk_cpp_VERSION
    HANDLE_VERSION_RANGE
)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [SDK]

set(rhino_sdk_cpp_PRECOMPILE_HEADERS rhinoSdkStdafxPreamble.h rhinoSdk.h RhRdkHeaders.h rhinoSdkChecks.h)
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
        file(STRINGS "${rhino_sdk_cpp_${settings}_XCCONFIG}" rows REGEX "^(GCC_PREPROCESSOR_DEFINITIONS|OTHER_CFLAGS) *=")
        foreach(row IN LISTS rows)
            if(row MATCHES "^([A-Z_]+) *= *(.*)$")
                separate_arguments(rhino_sdk_cpp_${settings}_${CMAKE_MATCH_1} UNIX_COMMAND "${CMAKE_MATCH_2}")
                list(REMOVE_ITEM rhino_sdk_cpp_${settings}_${CMAKE_MATCH_1} "$(inherited)")
            endif()
        endforeach()
    endforeach()
    list(FILTER rhino_sdk_cpp_Base_OTHER_CFLAGS EXCLUDE REGEX "^-W")
    foreach(library IN ITEMS RhCore OpenNURBS RhMaterialEditor)
        add_library(rhino_sdk_cpp::${library} INTERFACE IMPORTED)
        target_link_libraries(rhino_sdk_cpp::${library} INTERFACE "${rhino_sdk_cpp_${library}_IMPLIB}")
    endforeach()
    add_library(rhino_sdk_cpp::RhCommon INTERFACE IMPORTED)
    target_link_options(rhino_sdk_cpp::RhCommon INTERFACE "LINKER:-weak_library,${rhino_sdk_cpp_RhCommon_IMPLIB}")
    set_property(TARGET rhino_sdk_cpp::RhCommon APPEND PROPERTY INTERFACE_LINK_DEPENDS "${rhino_sdk_cpp_RhCommon_IMPLIB}")
    target_include_directories(rhino_sdk_cpp::RhCore INTERFACE "${rhino_sdk_cpp_INCLUDE_DIR}")
    target_include_directories(rhino_sdk_cpp::OpenNURBS INTERFACE "${rhino_sdk_cpp_OpenNURBS_INCLUDE_DIR}")
    target_compile_definitions(
        rhino_sdk_cpp::RhCore
        INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:$<IF:$<CONFIG:Debug>,${rhino_sdk_cpp_Debug_GCC_PREPROCESSOR_DEFINITIONS},${rhino_sdk_cpp_Release_GCC_PREPROCESSOR_DEFINITIONS}>>"
    )
    target_compile_options(rhino_sdk_cpp::RhCore INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:${rhino_sdk_cpp_Base_OTHER_CFLAGS};-ffile-prefix-map=$ENV{RHINO_SDK_CPP_ROOT}=rhino_sdk_cpp>")
    foreach(header IN LISTS rhino_sdk_cpp_PRECOMPILE_HEADERS)
        target_compile_options(rhino_sdk_cpp::RhCore INTERFACE "$<$<AND:$<COMPILE_LANGUAGE:OBJCXX>,$<BOOL:$<TARGET_PROPERTY:DISABLE_PRECOMPILE_HEADERS>>>:-include${header}>")
    endforeach()
    target_compile_options(
        rhino_sdk_cpp::RhCore
        INTERFACE
            "$<$<AND:$<COMPILE_LANGUAGE:OBJCXX>,$<NOT:$<BOOL:$<TARGET_PROPERTY:DISABLE_PRECOMPILE_HEADERS>>>,$<OR:$<BOOL:$<TARGET_PROPERTY:PRECOMPILE_HEADERS>>,$<BOOL:$<TARGET_PROPERTY:PRECOMPILE_HEADERS_REUSE_FROM>>>>:-fpch-validate-input-files-content>"
    )
    target_link_libraries(rhino_sdk_cpp::RhCore INTERFACE rhino_sdk_cpp::OpenNURBS)
    target_link_libraries(rhino_sdk_cpp::RhMaterialEditor INTERFACE rhino_sdk_cpp::RhCore)
endblock()

# --- [RUNTIME]

set(rhino_sdk_cpp_Runtime_ROOT "" CACHE PATH "Rhino application bundle suites and benchmarks load at run time")
block(SCOPE_FOR VARIABLES)
    set(apps "${rhino_sdk_cpp_Runtime_ROOT}")
    if(NOT apps)
        string(REGEX MATCH "^[0-9]+" major "${rhino_sdk_cpp_VERSION}")
        set(apps "$ENV{HOME}/Applications/Rhino ${major}.app" "/Applications/Rhino ${major}.app")
    endif()
    add_library(rhino_sdk_cpp::Runtime INTERFACE IMPORTED)
    foreach(app IN LISTS apps)
        target_link_options(rhino_sdk_cpp::Runtime INTERFACE "LINKER:-rpath,${app}/Contents/Frameworks" "LINKER:-rpath,${app}/Contents/MacOS")
    endforeach()
    set(image_io "${CMAKE_CURRENT_BINARY_DIR}/libOpenImageIORH.tbd")
    file(
        CONFIGURE
        OUTPUT "${image_io}"
        CONTENT
            [=[
--- !tapi-tbd
tbd-version: 4
targets: [ arm64-macos ]
install-name: '@rpath/libOpenImageIORH.dylib'
...
]=]
        @ONLY
    )
    add_library(rhino_sdk_cpp::OpenImageIO INTERFACE IMPORTED)
    target_link_libraries(rhino_sdk_cpp::OpenImageIO INTERFACE rhino_sdk_cpp::Runtime)
    target_link_options(rhino_sdk_cpp::OpenImageIO INTERFACE "LINKER:-needed_library,${image_io}")
endblock()
