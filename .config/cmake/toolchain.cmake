# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [APPLE]

if(CMAKE_HOST_APPLE AND NOT DEFINED CMAKE_CXX_COMPILER)
    set(CMAKE_C_COMPILER /usr/bin/clang)
    set(CMAKE_CXX_COMPILER /usr/bin/clang++)
endif()
if(CMAKE_HOST_APPLE AND NOT DEFINED CMAKE_OSX_DEPLOYMENT_TARGET)
    file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/../xcode.xcconfig" deployment REGEX "^MACOSX_DEPLOYMENT_TARGET *=")
    string(REGEX REPLACE "^[^=]*= *" "" CMAKE_OSX_DEPLOYMENT_TARGET "${deployment}")
endif()

# --- [HARDENING]

include("${CMAKE_CURRENT_LIST_DIR}/hardening.cmake")

# --- [SOURCE_PATHS]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -ffile-prefix-map=${CMAKE_SOURCE_DIR}=. -ffile-compilation-dir=.")
endforeach()

# --- [OBJECTIVE_CXX]

set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
foreach(
    variable
    IN
    ITEMS FLAGS FLAGS_DEBUG FLAGS_RELEASE FLAGS_RELWITHDEBINFO FLAGS_MINSIZEREL STANDARD_LIBRARIES
)
    set(CMAKE_OBJCXX_${variable}_INIT "${CMAKE_CXX_${variable}_INIT}")
endforeach()
