if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-document-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-document-tests annotation_test.mm files_test.mm history_test.mm objects_test.mm snapshots_test.mm)
target_link_libraries(rasm-rhino-document-tests PRIVATE magic_enum::magic_enum rasm-rhino-document-fixture rasm-rhino Boost::scope rhino_sdk_cpp::RhCore rhino_sdk_cpp::OpenImageIO)
set_target_properties(rasm-rhino-document-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-document-tests)
catch2_suite(rasm-rhino-document-tests TIMEOUT 30)
