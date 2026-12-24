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
    set(toolchain_flags " -ftrivial-auto-var-init=zero")
    set(toolchain_hardening EXTENSIVE)
    if(config STREQUAL "DEBUG" OR TOOLCHAIN_SANITIZERS)
        set(toolchain_flags " -ftrivial-auto-var-init=pattern")
        set(toolchain_hardening DEBUG)
    elseif(toolchain_system STREQUAL "Linux")
        string(APPEND toolchain_flags " -D_FORTIFY_SOURCE=3")
    endif()
    string(APPEND CMAKE_C_FLAGS_${config}_INIT "${toolchain_flags}")
    if(NOT toolchain_system STREQUAL "Windows")
        string(APPEND toolchain_flags " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_${toolchain_hardening}")
    endif()
    string(APPEND CMAKE_CXX_FLAGS_${config}_INIT "${toolchain_flags}")
endforeach()

# --- [DRIVER_FLAGS]

set(toolchain_flags " -fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off -ftrap-function=abort \"-ffile-prefix-map=${CMAKE_SOURCE_DIR}=.\" -ffile-compilation-dir=.")
if(TOOLCHAIN_SANITIZERS)
    list(JOIN TOOLCHAIN_SANITIZERS "," sanitizers)
    string(APPEND toolchain_flags " -fsanitize=${sanitizers} -fno-sanitize-recover=all -fno-omit-frame-pointer -fno-optimize-sibling-calls")
endif()
string(APPEND CMAKE_C_FLAGS_INIT "${toolchain_flags}")
string(APPEND CMAKE_CXX_FLAGS_INIT "${toolchain_flags}")

# --- [RELEASE]

list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES TOOLCHAIN_SANITIZERS)
string(APPEND CMAKE_C_FLAGS_RELEASE_INIT " -gline-tables-only")
string(APPEND CMAKE_CXX_FLAGS_RELEASE_INIT " -gline-tables-only")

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
