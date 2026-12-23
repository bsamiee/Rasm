if(NOT TARGET rasm-rhino-suite OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-document-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(
    annotation_test.mm
    files_test.mm
    history_test.mm
    objects_test.mm
    snapshots_test.mm
)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino rhino_sdk_cpp::RhCore)
catch2_suite(${PROJECT_NAME} TIMEOUT 30)
