cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [APPLE]

if(CMAKE_HOST_APPLE)
    if(NOT DEFINED CMAKE_CXX_COMPILER)
        set(CMAKE_C_COMPILER /usr/bin/clang)
        set(CMAKE_CXX_COMPILER /usr/bin/clang++)
        foreach(language IN ITEMS C CXX)
            foreach(config IN ITEMS RELEASE RELWITHDEBINFO)
                string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -gkey-instructions")
            endforeach()
        endforeach()
    endif()
    if(NOT DEFINED CMAKE_OSX_DEPLOYMENT_TARGET)
        block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_OSX_DEPLOYMENT_TARGET)
            file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig" deployment REGEX "^MACOSX_DEPLOYMENT_TARGET *=")
            set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig")
            if(NOT deployment MATCHES "^MACOSX_DEPLOYMENT_TARGET *= *([^ \t/]+)")
                message(FATAL_ERROR "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig states no MACOSX_DEPLOYMENT_TARGET, the macOS release every C++ target deploys to")
            endif()
            set(CMAKE_OSX_DEPLOYMENT_TARGET "${CMAKE_MATCH_1}")
        endblock()
    endif()
endif()

# --- [HARDENING]

include("${CMAKE_CURRENT_LIST_DIR}/hardening.cmake")

# --- [SOURCE_PATHS]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -ffile-prefix-map=${CMAKE_SOURCE_DIR}=. -ffile-compilation-dir=.")
endforeach()

# --- [DEBUG_INFO]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -g")
endforeach()

# --- [OBJECTIVE_CXX]

set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
foreach(
    variable
    IN
    ITEMS FLAGS FLAGS_DEBUG FLAGS_RELEASE FLAGS_RELWITHDEBINFO FLAGS_MINSIZEREL STANDARD_LIBRARIES
)
    if(DEFINED CMAKE_CXX_${variable}_INIT)
        set(CMAKE_OBJCXX_${variable}_INIT "${CMAKE_CXX_${variable}_INIT}")
    endif()
endforeach()
