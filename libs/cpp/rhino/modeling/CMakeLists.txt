if(NOT TARGET rasm-rhino-core)
    return()
endif()

project(rasm-rhino-modeling LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.mm")
add_library(rasm-rhino-modeling OBJECT ${units})
set_target_properties(rasm-rhino-modeling PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_link_libraries(
    rasm-rhino-modeling
    PRIVATE rasm-rhino-core rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum Boost::scope
)
