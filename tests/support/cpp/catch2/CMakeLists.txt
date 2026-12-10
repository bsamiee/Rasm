if(NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-test-catch2 LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-catch2 INTERFACE)
target_sources(rasm-test-catch2 INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES string_makers.hpp matchers.hpp)
target_include_directories(rasm-test-catch2 INTERFACE "${CMAKE_SOURCE_DIR}/libs/cpp")
target_link_libraries(rasm-test-catch2 INTERFACE Catch2::Catch2 magic_enum::magic_enum)

add_library(rasm-test-catch2-main STATIC main.cpp)
target_link_libraries(rasm-test-catch2-main PUBLIC rasm-test-catch2)
