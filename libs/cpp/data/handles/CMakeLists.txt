if(NOT boost-scope IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-handles VERSION 0.1.0 DESCRIPTION "Slot map with generation-checked native handles" LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies boost_scope)
find_package(${package_dependencies} CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-handles INTERFACE)
target_compile_features(rasm-handles INTERFACE cxx_std_26)
target_sources(rasm-handles INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES slot_map.hpp)
target_link_libraries(rasm-handles INTERFACE Boost::scope)
