if(NOT TARGET rasm-rhino-objects OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-document-fixture INTERFACE)
target_sources(rasm-rhino-document-fixture INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES headless_document.hpp)
target_link_libraries(rasm-rhino-document-fixture INTERFACE rhino_sdk_cpp::RhCore Boost::scope)
set_source_files_properties(headless_document.hpp PROPERTIES LANGUAGE OBJCXX)

if(NOT TARGET rasm-bench)
    return()
endif()

add_library(rasm-rhino-bench INTERFACE)
target_sources(rasm-rhino-bench INTERFACE $<TARGET_OBJECTS:rasm-rhino-objects> INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES runtime.hpp)
set_source_files_properties(runtime.hpp PROPERTIES LANGUAGE OBJCXX)
target_compile_definitions(rasm-rhino-bench INTERFACE "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
target_link_libraries(
    rasm-rhino-bench
    INTERFACE
        rasm-rhino-objects
        rasm-rhino-abi
        rasm-rhino-document-fixture
        rhino_sdk_cpp::RhCore
        rhino_sdk_cpp::RhMaterialEditor
        rhino_sdk_cpp::RhCommon
        rhino_sdk_cpp::OpenImageIO
        magic_enum::magic_enum
        unordered_dense::unordered_dense
)
