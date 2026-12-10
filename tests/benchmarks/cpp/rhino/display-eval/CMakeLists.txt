if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-rhino OR NOT TARGET rasm-bench-support OR NOT APPLE)
    return()
endif()

project(rasm-rhino-display-eval-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)
find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)
find_library(app_kit AppKit NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

get_target_property(rhino_units rasm-rhino SOURCES)
get_target_property(rhino_source rasm-rhino SOURCE_DIR)
list(FILTER rhino_units INCLUDE REGEX "^display/.*\\.mm$")
set(units "")
foreach(unit IN LISTS rhino_units)
    cmake_path(ABSOLUTE_PATH unit BASE_DIRECTORY "${rhino_source}" OUTPUT_VARIABLE absolute_unit)
    list(APPEND units "${absolute_unit}")
endforeach()
add_library(rasm-rhino-bench-production STATIC ${units})
target_compile_definitions(rasm-rhino-bench-production PRIVATE "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
target_link_libraries(rasm-rhino-bench-production PUBLIC rasm-rhino-runtime rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope PRIVATE "${app_kit}")

add_executable(rasm-rhino-display-eval-bench main.mm)
target_link_libraries(rasm-rhino-display-eval-bench PRIVATE rasm-rhino-bench-production rasm-bench-support)
set_target_properties(
    rasm-rhino-display-eval-bench
    PROPERTIES BUILD_RPATH "/Applications/Rhino 9.app/Contents/Frameworks;/Applications/Rhino 9.app/Contents/MacOS;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
