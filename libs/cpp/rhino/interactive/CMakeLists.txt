if(NOT TARGET rasm-rhino-viewport)
    return()
endif()

project(rasm-rhino-interactive LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)
find_package(unordered_dense CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.mm")
file(GLOB_RECURSE private_headers CONFIGURE_DEPENDS "*.hpp")
add_library(rasm-rhino-interactive OBJECT ${units})
set_target_properties(rasm-rhino-interactive PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(rasm-rhino-interactive PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES ${private_headers})
target_link_libraries(
    rasm-rhino-interactive
    PRIVATE rasm-rhino-core rasm-rhino-viewport rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
