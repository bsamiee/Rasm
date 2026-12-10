if(NOT APPLE OR NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-background LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(boost_scope CONFIG REQUIRED)
if(catch2 IN_LIST VCPKG_MANIFEST_FEATURES)
    find_package(Catch2 3 CONFIG REQUIRED)
    include(Catch)
endif()

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-background SHARED background.mm background.h background_spi.h)
target_link_libraries(rasm-background PRIVATE Boost::scope)
target_link_options(rasm-background PRIVATE "SHELL:-framework AppKit" "SHELL:-framework ApplicationServices" "SHELL:-framework CoreFoundation")
if(catch2 IN_LIST VCPKG_MANIFEST_FEATURES)
    add_executable(rasm-background-tests background_test.mm)
    target_link_libraries(rasm-background-tests PRIVATE rasm-background Catch2::Catch2WithMain)
    target_link_options(rasm-background-tests PRIVATE "SHELL:-framework AppKit" "SHELL:-framework CoreFoundation" "SHELL:-framework Foundation")
    catch_discover_tests(rasm-background-tests DISCOVERY_MODE PRE_TEST EXTRA_ARGS --warn=NoAssertions TEST_PREFIX "rasm-background-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 30)
endif()
