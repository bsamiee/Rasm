# --- [XCODE_TOOLCHAIN] ------------------------------------------------------------------

# --- [COMPILERS]

set(CMAKE_C_COMPILER /usr/bin/clang)
set(CMAKE_CXX_COMPILER /usr/bin/clang++)
set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
set(CMAKE_OBJCXX26_STANDARD_COMPILE_OPTION "-std=c++26")

# --- [PLATFORM]

file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig" deployment REGEX "^MACOSX_DEPLOYMENT_TARGET *=")
string(REGEX REPLACE "^[^=]*= *" "" CMAKE_OSX_DEPLOYMENT_TARGET "${deployment}")
find_file(stub NAMES OpenNURBS.tbd HINTS ENV RHINO_SDK_CPP_ROOT PATH_SUFFIXES lib NO_CACHE REQUIRED)
file(READ "${stub}" interface)
string(JSON targets ARRAY_SPLIT "${interface}" main_library target_info)
set(CMAKE_OSX_ARCHITECTURES "")
foreach(entry IN LISTS targets)
    string(JSON target GET "${entry}" target)
    if(target MATCHES "^(.+)-macos$")
        list(APPEND CMAKE_OSX_ARCHITECTURES "${CMAKE_MATCH_1}")
    endif()
endforeach()

# --- [HARDENING]

include("${CMAKE_CURRENT_LIST_DIR}/../hardening.cmake")

# --- [OBJECTIVE_CXX]

foreach(
    variable
    IN
    ITEMS FLAGS FLAGS_DEBUG FLAGS_RELEASE FLAGS_RELWITHDEBINFO FLAGS_MINSIZEREL
)
    set(CMAKE_OBJCXX_${variable}_INIT "${CMAKE_CXX_${variable}_INIT}")
endforeach()
