# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(macos_sdk QUIET COMPONENTS Foundation)

# --- [RESULTS] --------------------------------------------------------------------------

find_path(rhino_sdk_cpp_INCLUDE_DIR NAMES rhinoSdk.h HINTS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES inc NO_CACHE)
foreach(library IN ITEMS RhCore OpenNURBS RhMaterialEditor)
    find_file(rhino_sdk_cpp_${library}_IMPLIB NAMES ${library}.tbd HINTS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES lib NO_CACHE)
endforeach()
foreach(configuration IN ITEMS Debug Release)
    find_file(rhino_sdk_cpp_${configuration}_XCCONFIG NAMES ${configuration}.xcconfig HINTS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES XCConfig NO_CACHE)
endforeach()
include(FindPackageHandleStandardArgs)
find_package_handle_standard_args(
    rhino_sdk_cpp
    REQUIRED_VARS
        rhino_sdk_cpp_INCLUDE_DIR
        rhino_sdk_cpp_RhCore_IMPLIB
        rhino_sdk_cpp_OpenNURBS_IMPLIB
        rhino_sdk_cpp_RhMaterialEditor_IMPLIB
        rhino_sdk_cpp_Debug_XCCONFIG
        rhino_sdk_cpp_Release_XCCONFIG
        macos_sdk_FOUND
)

# --- [TARGETS] --------------------------------------------------------------------------

if(NOT rhino_sdk_cpp_FOUND OR TARGET rhino_sdk_cpp::RhCore)
    return()
endif()
foreach(configuration IN ITEMS Debug Release)
    file(STRINGS "${rhino_sdk_cpp_${configuration}_XCCONFIG}" rhino_sdk_cpp_${configuration}_DEFINITIONS REGEX "^GCC_PREPROCESSOR_DEFINITIONS *=")
    string(REGEX REPLACE "^[^=]*=" "" rhino_sdk_cpp_${configuration}_DEFINITIONS "${rhino_sdk_cpp_${configuration}_DEFINITIONS}")
    separate_arguments(rhino_sdk_cpp_${configuration}_DEFINITIONS UNIX_COMMAND "${rhino_sdk_cpp_${configuration}_DEFINITIONS}")
    list(REMOVE_ITEM rhino_sdk_cpp_${configuration}_DEFINITIONS "$(inherited)")
endforeach()
foreach(library IN ITEMS RhCore OpenNURBS RhMaterialEditor)
    add_library(rhino_sdk_cpp::${library} SHARED IMPORTED)
    set_property(TARGET rhino_sdk_cpp::${library} PROPERTY IMPORTED_IMPLIB "${rhino_sdk_cpp_${library}_IMPLIB}")
endforeach()
target_include_directories(rhino_sdk_cpp::RhCore INTERFACE "${rhino_sdk_cpp_INCLUDE_DIR}")
target_compile_definitions(rhino_sdk_cpp::RhCore INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:$<IF:$<CONFIG:Debug>,${rhino_sdk_cpp_Debug_DEFINITIONS},${rhino_sdk_cpp_Release_DEFINITIONS}>>")
target_compile_options(rhino_sdk_cpp::RhCore INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc;-fno-operator-names>")
foreach(header IN ITEMS rhinoSdkStdafxPreamble.h rhinoSdk.h RhRdkHeaders.h rhinoSdkChecks.h)
    target_precompile_headers(rhino_sdk_cpp::RhCore INTERFACE "$<$<COMPILE_LANGUAGE:OBJCXX>:<${header}$<ANGLE-R>>")
    target_compile_options(rhino_sdk_cpp::RhCore INTERFACE "$<$<AND:$<COMPILE_LANGUAGE:OBJCXX>,$<BOOL:$<TARGET_PROPERTY:DISABLE_PRECOMPILE_HEADERS>>>:-include${header}>")
endforeach()
target_link_options(rhino_sdk_cpp::RhCore INTERFACE -fobjc-link-runtime)
target_link_libraries(rhino_sdk_cpp::RhCore INTERFACE rhino_sdk_cpp::OpenNURBS macos_sdk::Foundation)
target_link_libraries(rhino_sdk_cpp::RhMaterialEditor INTERFACE rhino_sdk_cpp::RhCore)
