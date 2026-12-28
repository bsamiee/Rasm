cmake_minimum_required(VERSION 4.5)
project(sqlite-vec LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(unofficial-sqlite3 CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/VERSION" VERSION LIMIT_COUNT 1)
string(REGEX MATCH "^([0-9]+)\\.([0-9]+)\\.([0-9]+)" _ "${VERSION}")
set(VERSION_MAJOR "${CMAKE_MATCH_1}")
set(VERSION_MINOR "${CMAKE_MATCH_2}")
set(VERSION_PATCH "${CMAKE_MATCH_3}")
configure_file(sqlite-vec.h.tmpl sqlite-vec.h)
add_library(vec0 MODULE sqlite-vec.c)
set_target_properties(vec0 PROPERTIES PREFIX "")
target_compile_definitions(vec0 PRIVATE SQLITE_VEC_ENABLE_NEON)
target_include_directories(vec0 PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
target_link_libraries(vec0 PRIVATE "$<COMPILE_ONLY:unofficial::sqlite3::sqlite3>")

# --- [INSTALL] --------------------------------------------------------------------------

install(TARGETS vec0 LIBRARY DESTINATION bin)
