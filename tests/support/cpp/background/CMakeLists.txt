if(NOT APPLE OR NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-background LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_library(app_kit AppKit NO_CACHE REQUIRED)
find_library(application_services ApplicationServices NO_CACHE REQUIRED)
find_library(core_foundation CoreFoundation NO_CACHE REQUIRED)
if(catch2 IN_LIST VCPKG_MANIFEST_FEATURES)
    find_library(foundation Foundation NO_CACHE REQUIRED)
    find_package(Catch2 3 CONFIG REQUIRED)
    include(Catch)
endif()

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-background SHARED background.mm background.h background_spi.h)
target_link_libraries(rasm-background PRIVATE "${app_kit}" "${application_services}" "${core_foundation}")
if(catch2 IN_LIST VCPKG_MANIFEST_FEATURES)
    add_executable(rasm-background-tests background_test.mm)
    target_link_libraries(
        rasm-background-tests
        PRIVATE rasm-background "${app_kit}" "${core_foundation}" "${foundation}" Catch2::Catch2WithMain
    )
    catch_discover_tests(rasm-background-tests DISCOVERY_MODE PRE_TEST EXTRA_ARGS --warn=NoAssertions TEST_PREFIX "rasm-background-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 30)
endif()
