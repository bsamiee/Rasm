if(NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-rhino-package-tests LANGUAGES NONE)

# --- [TESTS] ----------------------------------------------------------------------------

set(runtime_option "-Drhino_runtime_link_options=")
if(TARGET rhino_sdk_cpp::OpenImageIO)
    get_target_property(rpaths rhino_sdk_cpp::Runtime INTERFACE_LINK_OPTIONS)
    get_target_property(image_io rhino_sdk_cpp::OpenImageIO INTERFACE_LINK_OPTIONS)
    set(runtime_option "-Drhino_runtime_link_options=${rpaths};${image_io}")
endif()
rasm_test_package(rasm-rhino BUILD_OPTIONS "${runtime_option}")
