include_guard(GLOBAL)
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
    if(NOT CMAKE_OSX_SYSROOT)
        set(CMAKE_OSX_SYSROOT macosx)
    endif()
    if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
        block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_OSX_DEPLOYMENT_TARGET)
            file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig" deployment REGEX "^MACOSX_DEPLOYMENT_TARGET *=")
            set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig")
            if(NOT deployment MATCHES "^MACOSX_DEPLOYMENT_TARGET *= *([^ \t/]+)")
                message(FATAL_ERROR "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig states no MACOSX_DEPLOYMENT_TARGET, the macOS release every C++ target deploys to")
            endif()
            set(CMAKE_OSX_DEPLOYMENT_TARGET "${CMAKE_MATCH_1}")
        endblock()
    endif()
    foreach(kind IN ITEMS EXE SHARED MODULE)
        string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    endforeach()
endif()

# --- [HARDENING]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -ftrivial-auto-var-init=pattern")
endforeach()
if(CMAKE_HOST_WIN32)
    string(APPEND CMAKE_CXX_FLAGS_INIT " -D_MSVC_STL_HARDENING=1")
else()
    string(APPEND CMAKE_CXX_FLAGS_DEBUG_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
endif()
foreach(config IN ITEMS RELEASE RELWITHDEBINFO)
    foreach(language IN ITEMS C CXX)
        string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -ftrivial-auto-var-init=zero")
        if(CMAKE_HOST_LINUX)
            string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -D_FORTIFY_SOURCE=3")
        endif()
    endforeach()
    if(NOT CMAKE_HOST_WIN32)
        string(APPEND CMAKE_CXX_FLAGS_${config}_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
    endif()
endforeach()

# --- [SANITIZERS]

set(RASM_SANITIZERS "" CACHE STRING "Sanitizers every target compiles and links with")
if(RASM_SANITIZERS)
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_C_FLAGS_INIT CMAKE_CXX_FLAGS_INIT)
        list(JOIN RASM_SANITIZERS "," sanitizers)
        foreach(language IN ITEMS C CXX)
            string(APPEND CMAKE_${language}_FLAGS_INIT " -fsanitize=${sanitizers} -fno-sanitize-recover=all -fno-omit-frame-pointer -fno-optimize-sibling-calls")
        endforeach()
    endblock()
    foreach(language IN ITEMS C CXX)
        foreach(config IN ITEMS RELEASE RELWITHDEBINFO)
            set(CMAKE_${language}_FLAGS_${config}_INIT "${CMAKE_${language}_FLAGS_DEBUG_INIT}")
        endforeach()
    endforeach()
endif()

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
    ITEMS FLAGS FLAGS_DEBUG FLAGS_RELEASE FLAGS_RELWITHDEBINFO STANDARD_LIBRARIES
)
    if(DEFINED CMAKE_CXX_${variable}_INIT)
        set(CMAKE_OBJCXX_${variable}_INIT "${CMAKE_CXX_${variable}_INIT}")
    endif()
endforeach()
