if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-rhino-interactive OR NOT APPLE)
    return()
endif()

project(rasm-rhino-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-bench STATIC)
set_target_properties(rasm-rhino-bench PROPERTIES LINKER_LANGUAGE OBJCXX)
target_link_libraries(
    rasm-rhino-bench
    PUBLIC
        rasm-rhino-core
        rasm-rhino-viewport
        rasm-rhino-interactive
        rasm-rhino-abi
        rhino_sdk_cpp::RhMaterialEditor
        rhino_sdk_cpp::RhCommon
        magic_enum::magic_enum
        Boost::scope
        unordered_dense::unordered_dense
        "$<TARGET_NAME_IF_EXISTS:rhino_sdk_cpp::Runtime>"
)
target_link_options(rasm-rhino-bench INTERFACE "SHELL:-framework AppKit")
