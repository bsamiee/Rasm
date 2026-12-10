if(NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-rhino-runtime)
    return()
endif()

project(rasm-rhino-runtime-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-runtime-handles-model OBJECT handles_fuzzer.cpp)
target_link_libraries(rasm-rhino-runtime-handles-model PRIVATE rasm-rhino-runtime magic_enum::magic_enum)

add_executable(rasm-rhino-runtime-tests handles_test.cpp status_decoding_test.cpp)
target_compile_definitions(rasm-rhino-runtime-tests PRIVATE RASM_HANDLES_SEED_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/handles_fuzzer_seed_corpus")
target_link_libraries(rasm-rhino-runtime-tests PRIVATE rasm-rhino-runtime rasm-rhino-runtime-handles-model rasm-test-catch2-main magic_enum::magic_enum)
catch_discover_tests(rasm-rhino-runtime-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-runtime-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE)

if("fuzzer-no-link" IN_LIST RASM_SANITIZERS)
    add_executable(rasm-rhino-runtime-handles-fuzzer)
    target_link_libraries(rasm-rhino-runtime-handles-fuzzer PRIVATE rasm-rhino-runtime-handles-model)
    set_target_properties(rasm-rhino-runtime-handles-fuzzer PROPERTIES LINKER_LANGUAGE CXX)
    target_link_options(rasm-rhino-runtime-handles-fuzzer PRIVATE -fsanitize=fuzzer)
    add_test(
        NAME rasm-rhino-runtime-handles-fuzzer
        COMMAND
            rasm-rhino-runtime-handles-fuzzer -runs=100000 -seed=1 -max_len=64 -rss_limit_mb=0 -malloc_limit_mb=2048 -create_missing_dirs=1
            "-artifact_prefix=${CMAKE_SOURCE_DIR}/.artifacts/crashes/rasm-rhino-runtime-handles-fuzzer-" "${CMAKE_CURRENT_BINARY_DIR}/rasm-rhino-runtime-handles-fuzzer_corpus"
            "${CMAKE_CURRENT_SOURCE_DIR}/handles_fuzzer_seed_corpus"
    )
endif()

if(APPLE AND (TARGET rasm-rhino OR "thread" IN_LIST RASM_SANITIZERS))
    enable_language(OBJCXX)
    find_library(foundation Foundation NO_CACHE REQUIRED)
    find_library(core_foundation CoreFoundation NO_CACHE REQUIRED)
    add_executable(rasm-rhino-runtime-boundary-tests boundary_callbacks_test.mm)
    set_target_properties(rasm-rhino-runtime-boundary-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
    target_link_libraries(
        rasm-rhino-runtime-boundary-tests
        PRIVATE rasm-rhino-runtime rasm-test-catch2-main magic_enum::magic_enum "${foundation}" "${core_foundation}"
    )
    catch_discover_tests(rasm-rhino-runtime-boundary-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-runtime-boundary-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 30)
endif()

if(APPLE AND TARGET rasm-rhino)
    find_package(rhino_sdk_cpp REQUIRED)
    string(REGEX MATCH "^[0-9]+" rhino_major "${rhino_sdk_cpp_VERSION}")
    find_path(
        rhino_frameworks
        NAMES OpenNURBS.framework
        PATHS "/Applications/Rhino ${rhino_major}.app/Contents/Frameworks" "$ENV{HOME}/Applications/Rhino ${rhino_major}.app/Contents/Frameworks"
        NO_DEFAULT_PATH
        NO_CACHE
        REQUIRED
    )
    cmake_path(SET rhino_contents NORMALIZE "${rhino_frameworks}/..")

    add_executable(rasm-rhino-runtime-interop-tests interop_test.mm)
    target_link_libraries(
        rasm-rhino-runtime-interop-tests
        PRIVATE rasm-rhino-runtime rasm-test-catch2-main magic_enum::magic_enum "$<COMPILE_ONLY:rhino_sdk_cpp::RhCore>" rhino_sdk_cpp::OpenNURBS "${foundation}"
    )
    set_target_properties(rasm-rhino-runtime-interop-tests PROPERTIES LINKER_LANGUAGE OBJCXX BUILD_RPATH "${rhino_frameworks};${rhino_contents}/MacOS")
    catch_discover_tests(rasm-rhino-runtime-interop-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-runtime-interop-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE)
endif()
