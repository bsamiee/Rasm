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
    if(NOT DEFINED CMAKE_C_COMPILER)
        set(CMAKE_C_COMPILER /usr/bin/clang)
    endif()
    if(NOT DEFINED CMAKE_CXX_COMPILER)
        set(CMAKE_CXX_COMPILER /usr/bin/clang++)
    endif()
    set(CMAKE_OBJC_LINK_OPTIONS_WARNING_AS_ERROR "LINKER:-fatal_warnings")
    set(CMAKE_OBJCXX_LINK_OPTIONS_WARNING_AS_ERROR "LINKER:-fatal_warnings")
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

set(TOOLCHAIN_LTO_CACHE_DIR "" CACHE PATH "Incremental ThinLTO cache directory for Release builds")
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES TOOLCHAIN_LTO_CACHE_DIR)
if(TOOLCHAIN_LTO_CACHE_DIR AND NOT TOOLCHAIN_SANITIZERS)
    file(MAKE_DIRECTORY "${TOOLCHAIN_LTO_CACHE_DIR}")
    foreach(language IN ITEMS C CXX)
        string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -flto=thin")
    endforeach()
    if(clang_target_system STREQUAL "Darwin")
        set(lto_cache_flag "-Wl,-cache_path_lto,${TOOLCHAIN_LTO_CACHE_DIR}")
    else()
        set(lto_cache_flag "-Wl,--thinlto-cache-dir=${TOOLCHAIN_LTO_CACHE_DIR}")
    endif()
    foreach(kind IN ITEMS EXE SHARED MODULE)
        string(APPEND CMAKE_${kind}_LINKER_FLAGS_RELEASE_INIT " -flto=thin \"${lto_cache_flag}\"")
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
