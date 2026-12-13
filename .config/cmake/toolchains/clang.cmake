include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [APPLE]

set(clang_target_system "${CMAKE_SYSTEM_NAME}")
if(NOT clang_target_system)
    set(clang_target_system "${CMAKE_HOST_SYSTEM_NAME}")
endif()
if(clang_target_system STREQUAL "Darwin")
    if(NOT DEFINED CMAKE_C_COMPILER)
        set(CMAKE_C_COMPILER /usr/bin/clang)
    endif()
    if(NOT DEFINED CMAKE_CXX_COMPILER)
        set(CMAKE_CXX_COMPILER /usr/bin/clang++)
    endif()
    foreach(language IN ITEMS C CXX)
        if(CMAKE_${language}_COMPILER MATCHES "^/usr/bin/clang([+][+])?$")
            foreach(config IN ITEMS RELEASE RELWITHDEBINFO)
                string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -gkey-instructions")
            endforeach()
        endif()
    endforeach()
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

set(RASM_SANITIZERS "" CACHE STRING "Sanitizers every target compiles and links with")
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES RASM_SANITIZERS)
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
    string(APPEND CMAKE_${language}_FLAGS_INIT " \"-ffile-prefix-map=${CMAKE_SOURCE_DIR}=.\" -ffile-compilation-dir=.")
endforeach()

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
