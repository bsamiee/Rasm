include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [APPLE]

if(DEFINED CMAKE_SYSTEM_NAME AND CMAKE_SYSTEM_NAME)
    set(clang_target_system "${CMAKE_SYSTEM_NAME}")
else()
    set(clang_target_system "${CMAKE_HOST_SYSTEM_NAME}")
endif()
if(clang_target_system STREQUAL "Darwin")
    set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_LIST_DIR}/macos/project.cmake")
    foreach(kind IN ITEMS EXE SHARED MODULE)
        string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    endforeach()
endif()

# --- [HARDENING]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off -ftrap-function=abort")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -ftrivial-auto-var-init=pattern")
endforeach()
if(clang_target_system STREQUAL "Windows")
    string(APPEND CMAKE_CXX_FLAGS_INIT " -D_MSVC_STL_HARDENING=1")
else()
    string(APPEND CMAKE_CXX_FLAGS_DEBUG_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
endif()
foreach(config IN ITEMS RELEASE RELWITHDEBINFO)
    foreach(language IN ITEMS C CXX)
        string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -ftrivial-auto-var-init=zero")
        if(clang_target_system STREQUAL "Linux")
            string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -D_FORTIFY_SOURCE=3")
        endif()
    endforeach()
    if(NOT clang_target_system STREQUAL "Windows")
        string(APPEND CMAKE_CXX_FLAGS_${config}_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
    endif()
endforeach()

# --- [SANITIZERS]

set(TOOLCHAIN_SANITIZERS "" CACHE STRING "Sanitizers every target compiles and links with")
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES TOOLCHAIN_SANITIZERS)
if(TOOLCHAIN_SANITIZERS)
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_C_FLAGS_INIT CMAKE_CXX_FLAGS_INIT)
        list(JOIN TOOLCHAIN_SANITIZERS "," sanitizers)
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

# --- [LTO]

set(TOOLCHAIN_LTO OFF CACHE BOOL "Compile and link Release targets with ThinLTO")
set(TOOLCHAIN_LTO_CACHE_DIR "" CACHE PATH "Incremental ThinLTO cache directory of Release links, which member targets pass to the linker on every configure")
set(TOOLCHAIN_LTO_CACHE_EXPIRATION 86400 CACHE STRING "Seconds a ThinLTO cache entry no link reads stays before the linker prunes it")
if(clang_target_system STREQUAL "Darwin" AND NOT CMAKE_LINKER_TYPE STREQUAL "LLD")
    set(TOOLCHAIN_LTO_CACHE_PERCENT 10 CACHE STRING "Apple ld ThinLTO cache limit as a percentage of available disk space")
else()
    set(TOOLCHAIN_LTO_CACHE_BYTES 8g CACHE STRING "LLD ThinLTO cache limit in bytes, with optional k, m or g suffix")
endif()
if(TOOLCHAIN_LTO AND NOT TOOLCHAIN_LTO_CACHE_DIR AND NOT TOOLCHAIN_SANITIZERS)
    block(SCOPE_FOR VARIABLES PROPAGATE TOOLCHAIN_LTO_CACHE_DIR)
        if(DEFINED ENV{XDG_CACHE_HOME} AND NOT "$ENV{XDG_CACHE_HOME}" STREQUAL "")
            set(lto_cache_base "$ENV{XDG_CACHE_HOME}")
        elseif(DEFINED ENV{LOCALAPPDATA} AND NOT "$ENV{LOCALAPPDATA}" STREQUAL "")
            set(lto_cache_base "$ENV{LOCALAPPDATA}")
        elseif(DEFINED ENV{HOME} AND NOT "$ENV{HOME}" STREQUAL "")
            set(lto_cache_base "$ENV{HOME}/.cache")
        else()
            set(lto_cache_base "${CMAKE_BINARY_DIR}/..")
        endif()
        set(TOOLCHAIN_LTO_CACHE_DIR "${lto_cache_base}/llvm/lto" CACHE PATH "Incremental ThinLTO cache directory of Release links, which member targets pass to the linker on every configure" FORCE)
    endblock()
endif()
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES TOOLCHAIN_LTO TOOLCHAIN_LTO_CACHE_DIR)
if(TOOLCHAIN_LTO_CACHE_DIR AND NOT TOOLCHAIN_SANITIZERS)
    file(MAKE_DIRECTORY "${TOOLCHAIN_LTO_CACHE_DIR}")
    foreach(language IN ITEMS C CXX)
        string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -flto=thin")
    endforeach()
    foreach(kind IN ITEMS EXE SHARED MODULE)
        string(APPEND CMAKE_${kind}_LINKER_FLAGS_RELEASE_INIT " -flto=thin")
    endforeach()
endif()

# --- [SOURCE_PATHS]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " \"-ffile-prefix-map=${CMAKE_SOURCE_DIR}=.\" -ffile-compilation-dir=.")
endforeach()

# --- [DEBUG_INFO]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -g")
    if(NOT clang_target_system STREQUAL "Windows")
        foreach(config IN ITEMS RELEASE RELWITHDEBINFO)
            string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -gkey-instructions")
        endforeach()
    endif()
endforeach()

# --- [OBJECTIVE_C]

foreach(language IN ITEMS C CXX)
    foreach(variable IN ITEMS COMPILER COMPILER_TARGET COMPILER_EXTERNAL_TOOLCHAIN)
        if(DEFINED CMAKE_${language}_${variable} AND NOT DEFINED CMAKE_OBJ${language}_${variable})
            set(CMAKE_OBJ${language}_${variable} "${CMAKE_${language}_${variable}}")
        endif()
    endforeach()
    foreach(
        variable
        IN
        ITEMS FLAGS FLAGS_DEBUG FLAGS_RELEASE FLAGS_RELWITHDEBINFO STANDARD_LIBRARIES
    )
        if(DEFINED CMAKE_${language}_${variable}_INIT)
            set(CMAKE_OBJ${language}_${variable}_INIT "${CMAKE_${language}_${variable}_INIT}")
        endif()
    endforeach()
endforeach()
