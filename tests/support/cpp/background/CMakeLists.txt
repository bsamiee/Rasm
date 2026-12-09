if(NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-background LANGUAGES OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_library(app_kit AppKit NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-background SHARED background.mm "${CMAKE_SOURCE_DIR}/libs/swift/macos/SPI/app_kit.h")
target_include_directories(rasm-background SYSTEM PRIVATE "${CMAKE_SOURCE_DIR}/libs/swift/macos")
target_link_libraries(rasm-background PRIVATE "${app_kit}")
