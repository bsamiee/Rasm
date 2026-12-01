cmake_minimum_required(VERSION 4.5)

if(CMAKE_DISABLE_FIND_PACKAGE_OpenImageDenoise)
    return()
endif()

project(rasm-oidn DESCRIPTION "Open Image Denoise's Metal device under a Rasm library name, loading in Rhino's process beside Rhino's own" HOMEPAGE_URL "https://github.com/bsamiee/Rasm" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG REQUIRED)
