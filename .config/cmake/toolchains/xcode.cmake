include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [COMPILERS]

block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_C_COMPILER CMAKE_CXX_COMPILER CMAKE_AR CMAKE_RANLIB)
    if(NOT DEFINED CMAKE_C_COMPILER OR NOT DEFINED CMAKE_CXX_COMPILER OR NOT DEFINED CMAKE_AR OR NOT DEFINED CMAKE_RANLIB)
        execute_process(
            COMMAND /usr/bin/xcrun --toolchain default --find clang++
            OUTPUT_VARIABLE xcode_cxx
            OUTPUT_STRIP_TRAILING_WHITESPACE
            COMMAND_ERROR_IS_FATAL ANY
        )
        cmake_path(GET xcode_cxx PARENT_PATH xcode_bin)
        foreach(pair IN ITEMS "CMAKE_C_COMPILER:clang" "CMAKE_CXX_COMPILER:clang++" "CMAKE_AR:ar" "CMAKE_RANLIB:ranlib")
            string(REPLACE ":" ";" pair "${pair}")
            list(GET pair 0 variable)
            list(GET pair 1 tool)
            if(NOT DEFINED ${variable})
                set(candidate "${xcode_bin}/${tool}")
                if(NOT EXISTS "${candidate}")
                    execute_process(
                        COMMAND /usr/bin/xcrun --toolchain default --find "${tool}"
                        OUTPUT_VARIABLE candidate
                        OUTPUT_STRIP_TRAILING_WHITESPACE
                        COMMAND_ERROR_IS_FATAL ANY
                    )
                endif()
                set(${variable} "${candidate}")
            endif()
        endforeach()
    endif()
endblock()

# --- [ASSERTION_SEMANTIC]

string(APPEND CMAKE_CXX_FLAGS_INIT " -fexperimental-library -D_LIBCPP_ASSERTION_SEMANTIC=_LIBCPP_ASSERTION_SEMANTIC_ENFORCE")

# --- [CLANG_SETTINGS]

include("${CMAKE_CURRENT_LIST_DIR}/clang.cmake")
