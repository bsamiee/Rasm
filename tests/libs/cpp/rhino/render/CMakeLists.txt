if(NOT TARGET rasm-rhino-suite OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-render-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_suite(contents_test.mm windows_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino Boost::scope rhino_sdk_cpp::RhCore rhino_sdk_cpp::RhMaterialEditor)
catch2_suite(${PROJECT_NAME} TIMEOUT 30)
