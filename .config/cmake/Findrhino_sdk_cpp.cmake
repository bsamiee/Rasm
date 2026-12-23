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

# --- [RUNTIME_DISCOVERY] ----------------------------------------------------------------

# --- [COMPATIBILITY]

function(rhino_sdk_cpp_validate_runtime valid contents)
    foreach(framework IN ITEMS RhCore OpenNURBS RhMaterialEditor RhCommon)
        if(NOT EXISTS "${contents}/Frameworks/${framework}.framework/${framework}")
            set(${valid} FALSE PARENT_SCOPE)
            return()
        endif()
    endforeach()
    if(NOT EXISTS "${contents}/Frameworks/libOpenImageIORH.dylib")
        set(${valid} FALSE PARENT_SCOPE)
    endif()
endfunction()

# --- [DISCOVERY]

set(rhino_sdk_cpp_Runtime_FOUND FALSE)
if(CMAKE_HOST_APPLE AND rhino_sdk_cpp_VERSION AND "Runtime" IN_LIST rhino_sdk_cpp_FIND_COMPONENTS)
    string(REGEX MATCH "^[0-9]+" major "${rhino_sdk_cpp_VERSION}")
    set(rhino_sdk_cpp_Runtime_ROOT "" CACHE PATH "Path to the Rhino application bundle for native runtime tests")
    if(rhino_sdk_cpp_Runtime_ROOT)
        set(apps "${rhino_sdk_cpp_Runtime_ROOT}")
    else()
        set(apps "$ENV{HOME}/Applications/Rhino ${major}.app" "/Applications/Rhino ${major}.app")
    endif()
    find_path(
        rhino_sdk_cpp_Runtime_CONTENTS
        NAMES MacOS/Rhinoceros
        PATHS ${apps}
        PATH_SUFFIXES Contents
        VALIDATOR rhino_sdk_cpp_validate_runtime
        NO_DEFAULT_PATH
        NO_CMAKE_FIND_ROOT_PATH
        NO_CACHE
        OPTIONAL
    )
    if(rhino_sdk_cpp_Runtime_CONTENTS)
        set(rhino_sdk_cpp_Runtime_FOUND TRUE)
    endif()
endif()

# --- [COMPONENTS] -----------------------------------------------------------------------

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
    HANDLE_COMPONENTS
)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [RUNTIME]

if(rhino_sdk_cpp_FOUND AND rhino_sdk_cpp_Runtime_FOUND AND NOT TARGET rhino_sdk_cpp::Runtime)
    set(frameworks "${rhino_sdk_cpp_Runtime_CONTENTS}/Frameworks")
    set(image_io "${frameworks}/libOpenImageIORH.dylib")
    add_library(rhino_sdk_cpp::Runtime INTERFACE IMPORTED)
    target_link_options(rhino_sdk_cpp::Runtime INTERFACE "LINKER:-rpath,${frameworks}" "LINKER:-rpath,${rhino_sdk_cpp_Runtime_CONTENTS}/MacOS")
    add_library(rhino_sdk_cpp::OpenImageIO INTERFACE IMPORTED)
    target_link_libraries(rhino_sdk_cpp::OpenImageIO INTERFACE rhino_sdk_cpp::Runtime)
    target_link_options(rhino_sdk_cpp::OpenImageIO INTERFACE "LINKER:-needed_library,${image_io}")
    set_property(TARGET rhino_sdk_cpp::OpenImageIO PROPERTY INTERFACE_LINK_DEPENDS "${image_io}")
endif()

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
