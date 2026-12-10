if(NOT APPLE OR NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-background LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_library(app_kit AppKit NO_CACHE REQUIRED)
find_library(application_services ApplicationServices NO_CACHE REQUIRED)
find_library(core_foundation CoreFoundation NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-background SHARED background.mm background.h background_spi.h)
target_link_libraries(rasm-background PRIVATE "${app_kit}" "${application_services}" "${core_foundation}")