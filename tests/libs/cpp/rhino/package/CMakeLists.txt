if(NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-rhino-package-tests LANGUAGES NONE)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [RUNTIME]

set(runtime_option "-Drhino_runtime_link_options=")
if(TARGET rhino_sdk_cpp::OpenImageIO)
    get_target_property(rpaths rhino_sdk_cpp::Runtime INTERFACE_LINK_OPTIONS)
    get_target_property(image_io rhino_sdk_cpp::OpenImageIO INTERFACE_LINK_OPTIONS)
    set(runtime_option "-Drhino_runtime_link_options=${rpaths};${image_io}")
endif()

set(host_dependencies "")
foreach(component IN ITEMS RhCore OpenNURBS RhMaterialEditor RhCommon)
    get_property(libraries TARGET rhino_sdk_cpp::${component} PROPERTY INTERFACE_LINK_LIBRARIES)
    get_property(link_dependencies TARGET rhino_sdk_cpp::${component} PROPERTY INTERFACE_LINK_DEPENDS)
    foreach(stub IN LISTS libraries link_dependencies)
        if(stub MATCHES "\\.tbd$")
            set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${stub}")
            file(READ "${stub}" interface)
            string(JSON install_names ARRAY_SPLIT "${interface}" main_library install_names)
            foreach(record IN LISTS install_names)
                string(JSON install_name GET "${record}" name)
                list(APPEND host_dependencies "${install_name}")
            endforeach()
        endif()
    endforeach()
endforeach()
list(REMOVE_DUPLICATES host_dependencies)

# --- [CONSUMER]

test_package(rasm-rhino BUILD_OPTIONS "${runtime_option}" "-Drhino_host_dependencies=${host_dependencies}")
