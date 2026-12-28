project(rasm-rhino-session-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_rhino_suite(${PROJECT_NAME} LIBRARIES rasm-rhino)

# --- [PACKAGE]

test_package(
    rasm-rhino
    CLIENT client.c
    HOST rhino_sdk_cpp::RhCore rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::RhCommon
    RUNTIME rhino_sdk_cpp::Runtime rhino_sdk_cpp::OpenImageIO
)
