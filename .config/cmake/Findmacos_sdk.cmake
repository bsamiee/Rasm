# --- [RESULTS] --------------------------------------------------------------------------

foreach(component IN LISTS macos_sdk_FIND_COMPONENTS)
    find_library(macos_sdk_${component}_FRAMEWORK NAMES ${component} NO_CACHE)
    if(macos_sdk_${component}_FRAMEWORK)
        set(macos_sdk_${component}_FOUND TRUE)
    endif()
endforeach()
include(FindPackageHandleStandardArgs)
find_package_handle_standard_args(macos_sdk HANDLE_COMPONENTS)

# --- [TARGETS] --------------------------------------------------------------------------

foreach(component IN LISTS macos_sdk_FIND_COMPONENTS)
    if(macos_sdk_${component}_FOUND AND NOT TARGET macos_sdk::${component})
        add_library(macos_sdk::${component} INTERFACE IMPORTED)
        target_link_libraries(macos_sdk::${component} INTERFACE "$<LINK_LIBRARY:FRAMEWORK,${macos_sdk_${component}_FRAMEWORK}>")
    endif()
endforeach()
