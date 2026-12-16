if(NOT TARGET rasm-rhino-document OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-document-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-document-tests objects_test.mm)
target_link_libraries(rasm-rhino-document-tests PRIVATE rasm-rhino-document rasm-rhino-values rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::OpenImageIO)
set_target_properties(rasm-rhino-document-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-document-tests)
rasm_test(rasm-rhino-document-tests TIMEOUT 30)
