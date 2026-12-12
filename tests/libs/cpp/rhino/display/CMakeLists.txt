if(NOT TARGET rasm-rhino OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-rhino-display-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3.8 CONFIG REQUIRED)
find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)
find_package(unordered_dense CONFIG REQUIRED)
include(Catch)

string(REGEX MATCH "^[0-9]+" rhino_major "${rhino_sdk_cpp_VERSION}")
find_path(
    rhino_frameworks
    NAMES RhCore.framework
    PATHS "/Applications/Rhino ${rhino_major}.app/Contents/Frameworks" "$ENV{HOME}/Applications/Rhino ${rhino_major}.app/Contents/Frameworks"
    NO_DEFAULT_PATH
    NO_CACHE
    REQUIRED
)
cmake_path(SET rhino_contents NORMALIZE "${rhino_frameworks}/..")
find_library(rhino_open_image_io NAMES OpenImageIORH PATHS "${rhino_frameworks}" NO_DEFAULT_PATH NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

set_source_files_properties(list_validation_fuzzer.cpp PROPERTIES LANGUAGE OBJCXX)
add_library(rasm-rhino-display-model OBJECT list_validation_fuzzer.cpp)
target_link_libraries(
    rasm-rhino-display-model
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
target_compile_definitions(rasm-rhino-display-model PUBLIC "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")

set(objects
    $<TARGET_OBJECTS:rasm-rhino>
    $<TARGET_OBJECTS:rasm-rhino-core>
    $<TARGET_OBJECTS:rasm-rhino-modeling>
    $<TARGET_OBJECTS:rasm-rhino-document>
    $<TARGET_OBJECTS:rasm-rhino-events>
    $<TARGET_OBJECTS:rasm-rhino-render>
    $<TARGET_OBJECTS:rasm-rhino-viewport>
    $<TARGET_OBJECTS:rasm-rhino-interactive>
)
add_executable(rasm-rhino-display-tests list_validation_test.mm evaluations_formats_test.mm frames_hit_testing_test.mm ${objects})
target_compile_definitions(rasm-rhino-display-tests PRIVATE RASM_LIST_VALIDATION_SEED_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus")
target_link_libraries(rasm-rhino-display-tests PRIVATE rasm-rhino-display-model rasm-test-catch2-main rhino_sdk_cpp::RhCommon)
target_link_options(rasm-rhino-display-tests PRIVATE "SHELL:-framework AppKit" "LINKER:-needed_library,${rhino_open_image_io}")
set_target_properties(rasm-rhino-display-tests PROPERTIES LINKER_LANGUAGE OBJCXX BUILD_RPATH "${rhino_frameworks};${rhino_contents}/MacOS")
catch_discover_tests(rasm-rhino-display-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-display-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 30)

if("fuzzer-no-link" IN_LIST RASM_SANITIZERS)
    add_executable(rasm-rhino-display-fuzzer ${objects})
    target_link_libraries(rasm-rhino-display-fuzzer PRIVATE rasm-rhino-display-model rhino_sdk_cpp::RhCommon)
    set_target_properties(rasm-rhino-display-fuzzer PROPERTIES LINKER_LANGUAGE OBJCXX BUILD_RPATH "${rhino_frameworks};${rhino_contents}/MacOS")
    target_link_options(rasm-rhino-display-fuzzer PRIVATE -fsanitize=fuzzer "SHELL:-framework AppKit" "LINKER:-needed_library,${rhino_open_image_io}")
    add_test(
        NAME rasm-rhino-display-fuzzer
        COMMAND
            rasm-rhino-display-fuzzer -runs=100000 -seed=1 -create_missing_dirs=1 "${CMAKE_CURRENT_BINARY_DIR}/list_validation_fuzzer_corpus"
            "${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus"
    )
endif()
