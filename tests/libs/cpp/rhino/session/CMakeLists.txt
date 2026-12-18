if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-session-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-session-tests library_test.mm)
target_link_libraries(rasm-rhino-session-tests PRIVATE rasm-rhino-suite rasm-rhino Boost::scope rhino_sdk_cpp::OpenImageIO)
target_link_options(rasm-rhino-session-tests PRIVATE "SHELL:-framework CoreFoundation")
set_target_properties(rasm-rhino-session-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-session-tests)
catch2_suite(rasm-rhino-session-tests TIMEOUT 30)
