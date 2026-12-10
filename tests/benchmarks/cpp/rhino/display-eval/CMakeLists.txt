if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-rhino-interactive OR NOT TARGET rasm-bench-support OR NOT APPLE)
    return()
endif()

project(rasm-rhino-display-eval-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)
find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)
find_package(unordered_dense CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-bench-production STATIC $<TARGET_OBJECTS:rasm-rhino-core> $<TARGET_OBJECTS:rasm-rhino-viewport> $<TARGET_OBJECTS:rasm-rhino-interactive>)
target_link_libraries(
    rasm-rhino-bench-production
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
target_link_options(rasm-rhino-bench-production INTERFACE "SHELL:-framework AppKit")

add_executable(rasm-rhino-display-eval-bench main.mm)
target_link_libraries(rasm-rhino-display-eval-bench PRIVATE rasm-rhino-bench-production rasm-bench-support)
set_target_properties(
    rasm-rhino-display-eval-bench
    PROPERTIES BUILD_RPATH "/Applications/Rhino 9.app/Contents/Frameworks;/Applications/Rhino 9.app/Contents/MacOS;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
