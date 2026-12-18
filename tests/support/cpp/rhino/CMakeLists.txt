if(NOT TARGET rasm-rhino-objects)
    return()
endif()

project(rasm-rhino-bench LANGUAGES CXX OBJCXX)

set(document_headers geometry_kernel.hpp headless_document.hpp library_session.hpp top_view.hpp)
set_source_files_properties(${document_headers} evaluated_list.hpp PROPERTIES LANGUAGE OBJCXX)

add_library(rasm-rhino-document-fixture INTERFACE)
target_sources(rasm-rhino-document-fixture INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES ${document_headers})
target_link_libraries(rasm-rhino-document-fixture INTERFACE rasm-rhino-abi rhino_sdk_cpp::RhCore Boost::scope)

find_library(foundation_framework Foundation NO_CACHE REQUIRED)
add_library(rasm-rhino-scene-fixture INTERFACE)
target_sources(rasm-rhino-scene-fixture INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES evaluated_list.hpp)
target_link_libraries(
    rasm-rhino-scene-fixture
    INTERFACE rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum unordered_dense::unordered_dense "${foundation_framework}"
)

if(TARGET rasm-test-catch2)
    add_library(rasm-rhino-suite OBJECT geometry_kernel.mm)
    target_include_directories(rasm-rhino-suite PRIVATE ..)
    target_link_libraries(
        rasm-rhino-suite
        PRIVATE Catch2::Catch2 Boost::scope "$<LINK_ONLY:rhino_sdk_cpp::RhCore>"
        INTERFACE rasm-rhino-document-fixture
    )
endif()

if(TARGET rasm-bench AND TARGET rhino_sdk_cpp::OpenImageIO)
    add_library(rasm-rhino-bench INTERFACE)
    target_sources(rasm-rhino-bench INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES runtime.hpp)
    set_source_files_properties(runtime.hpp PROPERTIES LANGUAGE OBJCXX)
    target_link_libraries(
        rasm-rhino-bench
        INTERFACE
            rasm-bench
            rasm-rhino-document-fixture
            "$<COMPILE_ONLY:rasm-rhino>"
            rasm-rhino-objects
            $<TARGET_OBJECTS:rasm-rhino-objects>
            rhino_sdk_cpp::OpenImageIO
            magic_enum::magic_enum
            unordered_dense::unordered_dense
    )
endif()
