if(NOT TARGET rasm-rhino-core)
    return()
endif()

project(rasm-rhino-events LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.mm")
file(GLOB private_headers CONFIGURE_DEPENDS "*.hpp")
add_library(rasm-rhino-events OBJECT ${units})
set_target_properties(rasm-rhino-events PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(rasm-rhino-events PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES ${private_headers})
target_link_libraries(
    rasm-rhino-events
    PRIVATE rasm-rhino-core rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope
)
