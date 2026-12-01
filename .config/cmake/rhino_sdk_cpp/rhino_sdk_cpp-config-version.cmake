cmake_policy(VERSION 4.5)

# --- [VERSION] --------------------------------------------------------------------------

find_file(rhino_sdk_cpp_VERSION_HEADER NAMES Version.h PATHS ENV RHINO_SDK_CPP_ROOT NO_DEFAULT_PATH NO_CACHE)
if(rhino_sdk_cpp_VERSION_HEADER)
    file(STRINGS "${rhino_sdk_cpp_VERSION_HEADER}" PACKAGE_VERSION REGEX "^#define VERSION_WITH_PERIODS ")
    string(REGEX REPLACE "^#define VERSION_WITH_PERIODS +" "" PACKAGE_VERSION "${PACKAGE_VERSION}")
endif()
include(FindPackageHandleStandardArgs)
find_package_check_version("${PACKAGE_VERSION}" PACKAGE_VERSION_COMPATIBLE HANDLE_VERSION_RANGE)
set(PACKAGE_VERSION_EXACT "${PACKAGE_VERSION_COMPATIBLE}")
