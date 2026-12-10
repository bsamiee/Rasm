if(NOT TARGET rasm-rhino-abi OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-rhino-core-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-status-tests status_decoding_test.cpp)
target_link_libraries(rasm-rhino-status-tests PRIVATE rasm-rhino-abi rasm-test-catch2-main magic_enum::magic_enum)
catch_discover_tests(rasm-rhino-status-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-status-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE)

if(APPLE AND (TARGET rasm-rhino-core OR "thread" IN_LIST RASM_SANITIZERS))
    enable_language(OBJCXX)
    add_executable(rasm-rhino-boundary-tests boundary_callbacks_test.mm)
    if(TARGET rasm-rhino-core)
        target_sources(rasm-rhino-boundary-tests PRIVATE $<TARGET_OBJECTS:rasm-rhino-core>)
    else()
        target_sources(rasm-rhino-boundary-tests PRIVATE "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/core/main_thread.mm")
    endif()
    set_target_properties(rasm-rhino-boundary-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
    target_link_libraries(rasm-rhino-boundary-tests PRIVATE rasm-rhino-abi rasm-test-catch2-main magic_enum::magic_enum)
    target_link_options(rasm-rhino-boundary-tests PRIVATE "SHELL:-framework Foundation" "SHELL:-framework CoreFoundation")
    catch_discover_tests(rasm-rhino-boundary-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-boundary-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 30)
endif()

if(TARGET rasm-rhino-core)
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

    add_executable(rasm-rhino-interop-tests interop_test.mm)
    target_link_libraries(
        rasm-rhino-interop-tests
        PRIVATE rasm-rhino-abi rasm-test-catch2-main magic_enum::magic_enum "$<COMPILE_ONLY:rhino_sdk_cpp::RhCore>" rhino_sdk_cpp::OpenNURBS
    )
    target_link_options(rasm-rhino-interop-tests PRIVATE "SHELL:-framework Foundation")
    set_target_properties(rasm-rhino-interop-tests PROPERTIES LINKER_LANGUAGE OBJCXX BUILD_RPATH "${rhino_frameworks};${rhino_contents}/MacOS")
    catch_discover_tests(rasm-rhino-interop-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-rhino-interop-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE)
endif()
