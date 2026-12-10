if(NOT boost-scope IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-handles LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(boost_scope CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-handles INTERFACE)
target_sources(rasm-handles INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES pool.hpp)
target_link_libraries(rasm-handles INTERFACE Boost::scope)
