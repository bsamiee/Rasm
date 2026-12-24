include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [DARWIN_LINKER]

if(toolchain_system STREQUAL "Darwin")
    foreach(kind IN ITEMS EXE SHARED MODULE)
        string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    endforeach()
endif()

# --- [HARDENING]

set(TOOLCHAIN_SANITIZERS "" CACHE STRING "Sanitizers every target compiles and links with")
if(toolchain_system STREQUAL "Windows")
    string(APPEND CMAKE_CXX_FLAGS_INIT " -D_MSVC_STL_HARDENING=1")
endif()
foreach(config IN ITEMS DEBUG RELEASE RELWITHDEBINFO)
    if(config STREQUAL "DEBUG" OR TOOLCHAIN_SANITIZERS)
        foreach(language IN ITEMS C CXX)
            string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -ftrivial-auto-var-init=pattern")
        endforeach()
        if(NOT toolchain_system STREQUAL "Windows")
            string(APPEND CMAKE_CXX_FLAGS_${config}_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
        endif()
    else()
        foreach(language IN ITEMS C CXX)
            string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -ftrivial-auto-var-init=zero")
            if(toolchain_system STREQUAL "Linux")
                string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -D_FORTIFY_SOURCE=3")
            endif()
        endforeach()
        if(NOT toolchain_system STREQUAL "Windows")
            string(APPEND CMAKE_CXX_FLAGS_${config}_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
        endif()
    endif()
endforeach()

# --- [DRIVER_FLAGS]

block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_C_FLAGS_INIT CMAKE_CXX_FLAGS_INIT)
    set(flags " -fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off -ftrap-function=abort")
    if(TOOLCHAIN_SANITIZERS)
        list(JOIN TOOLCHAIN_SANITIZERS "," sanitizers)
        string(APPEND flags " -fsanitize=${sanitizers} -fno-sanitize-recover=all -fno-omit-frame-pointer -fno-optimize-sibling-calls")
    endif()
    foreach(language IN ITEMS C CXX)
        string(APPEND CMAKE_${language}_FLAGS_INIT "${flags} \"-ffile-prefix-map=${CMAKE_SOURCE_DIR}=.\" -ffile-compilation-dir=.")
    endforeach()
endblock()

# --- [LTO]

set(TOOLCHAIN_LTO OFF CACHE BOOL "Compile and link Release targets with ThinLTO")
set(TOOLCHAIN_LTO_CACHE_DIR "$ENV{TOOLCHAIN_LTO_CACHE_DIR}" CACHE PATH "Incremental ThinLTO cache directory of Release links")
set(TOOLCHAIN_LTO_CACHE_EXPIRATION 86400 CACHE STRING "Seconds a ThinLTO cache entry no link reads stays before the linker prunes it")
set(TOOLCHAIN_LTO_CACHE_PERCENT 10 CACHE STRING "ThinLTO cache limit of Apple links as a percentage of available disk space")
set(TOOLCHAIN_LTO_CACHE_BYTES 8g CACHE STRING "ThinLTO cache limit of other links in bytes, with optional k, m or g suffix")
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES TOOLCHAIN_SANITIZERS TOOLCHAIN_LTO TOOLCHAIN_LTO_CACHE_DIR)
if(TOOLCHAIN_LTO AND NOT TOOLCHAIN_SANITIZERS)
    set(lto " -flto=thin")
    if(TOOLCHAIN_LTO_CACHE_DIR)
        set(policy "prune_after=${TOOLCHAIN_LTO_CACHE_EXPIRATION}s:cache_size_bytes=${TOOLCHAIN_LTO_CACHE_BYTES}")
        if(toolchain_system STREQUAL "Darwin")
            string(
                APPEND lto
                " \"-Wl,-cache_path_lto,${TOOLCHAIN_LTO_CACHE_DIR}\" -Wl,-prune_after_lto,${TOOLCHAIN_LTO_CACHE_EXPIRATION} -Wl,-max_relative_cache_size_lto,${TOOLCHAIN_LTO_CACHE_PERCENT}"
            )
        elseif(toolchain_system STREQUAL "Windows")
            string(APPEND lto " \"-Wl,/lldltocache:${TOOLCHAIN_LTO_CACHE_DIR}\" -Wl,/lldltocachepolicy:${policy}")
        else()
            string(APPEND lto " \"-Wl,--thinlto-cache-dir=${TOOLCHAIN_LTO_CACHE_DIR}\" -Wl,--thinlto-cache-policy=${policy}")
        endif()
    endif()
    foreach(language IN ITEMS C CXX)
        string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -flto=thin")
    endforeach()
    foreach(kind IN ITEMS EXE SHARED MODULE)
        string(APPEND CMAKE_${kind}_LINKER_FLAGS_RELEASE_INIT "${lto}")
    endforeach()
endif()

# --- [DEBUG_INFO]

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -g")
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
