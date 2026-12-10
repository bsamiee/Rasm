if(NOT TARGET rasm-rhino-core)
    return()
endif()

project(rasm-rhino-viewport LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.mm")
file(GLOB private_headers CONFIGURE_DEPENDS "*.hpp")
add_library(rasm-rhino-viewport OBJECT ${units})
set_target_properties(rasm-rhino-viewport PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(rasm-rhino-viewport PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES ${private_headers})
target_link_libraries(
    rasm-rhino-viewport
    PRIVATE rasm-rhino-core rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum Boost::scope
)
