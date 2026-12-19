if(NOT TARGET rasm-rhino-suite OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-viewport-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_suite(depth_test.mm frames_test.mm views_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino magic_enum::magic_enum Boost::scope rhino_sdk_cpp::RhCore)
catch2_suite(${PROJECT_NAME} TIMEOUT 30)
