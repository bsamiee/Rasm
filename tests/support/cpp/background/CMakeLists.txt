if(NOT APPLE OR NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-background LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(boost_scope CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-background SHARED background.mm background.h background_spi.h)
target_link_libraries(rasm-background PRIVATE Boost::scope)
target_link_options(rasm-background PRIVATE "SHELL:-framework AppKit" "SHELL:-framework ApplicationServices" "SHELL:-framework CoreFoundation")
if(TARGET rasm-test-catch2-main)
    add_executable(rasm-background-tests background_test.mm)
    target_link_libraries(rasm-background-tests PRIVATE rasm-background rasm-test-catch2-main)
    target_link_options(rasm-background-tests PRIVATE "SHELL:-framework AppKit" "SHELL:-framework CoreFoundation" "SHELL:-framework Foundation")
    rasm_test(rasm-background-tests TIMEOUT 30)
endif()
