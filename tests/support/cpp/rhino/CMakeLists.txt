if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-rhino-interactive OR NOT APPLE)
    return()
endif()

project(rasm-rhino-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)
find_package(unordered_dense CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-bench STATIC $<TARGET_OBJECTS:rasm-rhino-core> $<TARGET_OBJECTS:rasm-rhino-viewport> $<TARGET_OBJECTS:rasm-rhino-interactive>)
target_link_libraries(
    rasm-rhino-bench
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::RhCommon magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
target_link_options(rasm-rhino-bench INTERFACE "SHELL:-framework AppKit")
