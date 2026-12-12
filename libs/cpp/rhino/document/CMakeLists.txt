if(NOT TARGET rasm-rhino-core)
    return()
endif()

project(rasm-rhino-document LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.mm")
file(GLOB private_headers CONFIGURE_DEPENDS "*.hpp")
add_library(rasm-rhino-document OBJECT ${units})
set_target_properties(rasm-rhino-document PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(rasm-rhino-document PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES ${private_headers})
target_link_libraries(
    rasm-rhino-document
    PRIVATE rasm-rhino-core rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum Boost::scope
)
