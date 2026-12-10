if(NOT TARGET rasm-rhino OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-rhino-modeling-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(rhino_sdk_cpp REQUIRED)
include(Catch)
string(REGEX MATCH "^[0-9]+" rhino_major "${rhino_sdk_cpp_VERSION}")
find_path(
    rhino_frameworks
    NAMES RhCore.framework
    PATHS "$ENV{HOME}/Applications/Rhino ${rhino_major}.app/Contents/Frameworks" "/Applications/Rhino ${rhino_major}.app/Contents/Frameworks"
    NO_DEFAULT_PATH
    NO_CACHE
    REQUIRED
)
cmake_path(SET rhino_contents NORMALIZE "${rhino_frameworks}/..")
find_library(rhino_open_image_io NAMES OpenImageIORH PATHS "${rhino_frameworks}" NO_DEFAULT_PATH NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-modeling-tests modeling_cages_test.mm)
target_link_libraries(rasm-rhino-modeling-tests PRIVATE rasm-rhino rasm-test-catch2 magic_enum::magic_enum rhino_sdk_cpp::RhCore)
target_link_options(rasm-rhino-modeling-tests PRIVATE "LINKER:-needed_library,${rhino_open_image_io}")
set_target_properties(rasm-rhino-modeling-tests PROPERTIES LINKER_LANGUAGE OBJCXX BUILD_RPATH "${rhino_frameworks};${rhino_contents}/MacOS")
catch_discover_tests(rasm-rhino-modeling-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-modeling-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 30)
