include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [COMPILERS]

find_program(CMAKE_CXX_COMPILER clang++ REQUIRED)
block(SCOPE_FOR VARIABLES)
    execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang OUTPUT_VARIABLE clang OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang-scan-deps OUTPUT_VARIABLE scanner OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    find_program(CMAKE_C_COMPILER "${clang}" REQUIRED)
    find_program(CMAKE_CXX_COMPILER_CLANG_SCAN_DEPS "${scanner}" REQUIRED)
endblock()

# --- [RUNTIME_FLAGS]

if(CMAKE_HOST_LINUX)
    set(CMAKE_LINKER_TYPE LLD)
    set(CMAKE_POSITION_INDEPENDENT_CODE ON)
    string(APPEND CMAKE_CXX_FLAGS_INIT " -stdlib=libc++")
    foreach(language IN ITEMS C CXX)
        foreach(config IN ITEMS DEBUG RELWITHDEBINFO RELEASE)
            string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -glldb")
        endforeach()
    endforeach()
    foreach(kind IN ITEMS EXE SHARED MODULE)
        set(CMAKE_${kind}_LINKER_FLAGS_INIT "--rtlib=compiler-rt --unwindlib=libunwind -static-libgcc -Wl,--exclude-libs,libc++.a:libc++abi.a")
    endforeach()
elseif(CMAKE_HOST_APPLE)
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_EXE_LINKER_FLAGS_INIT CMAKE_SHARED_LINKER_FLAGS_INIT CMAKE_MODULE_LINKER_FLAGS_INIT)
        execute_process(COMMAND xcrun --find ld OUTPUT_VARIABLE linker OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
        foreach(kind IN ITEMS EXE SHARED MODULE)
            string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " \"--ld-path=${linker}\"")
        endforeach()
    endblock()
endif()

# --- [STANDARD_LIBRARIES]

if(NOT CMAKE_HOST_WIN32)
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_CXX_STANDARD_LIBRARIES_INIT)
        if(CMAKE_HOST_APPLE)
            set(loaded "-Wl,-load_hidden,")
            set(archives libc++.a)
            set(system -lc++abi)
        else()
            set(loaded "")
            set(archives libc++.a libc++abi.a)
            set(system "")
        endif()
        set(standard -nostdlib++)
        foreach(archive IN LISTS archives)
            execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-file-name=${archive} OUTPUT_VARIABLE path OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
            cmake_path(NORMAL_PATH path)
            list(APPEND standard "${loaded}${path}")
        endforeach()
        list(APPEND standard ${system})
        list(JOIN standard " " CMAKE_CXX_STANDARD_LIBRARIES_INIT)
    endblock()
endif()

# --- [LIBRARY_HEADERS]

if(CMAKE_HOST_APPLE)
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_CXX_FLAGS_INIT)
        execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-resource-dir OUTPUT_VARIABLE resources OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
        cmake_path(SET headers NORMALIZE "${resources}/../../../include/c++/v1")
        string(APPEND CMAKE_CXX_FLAGS_INIT " \"-stdlib++-isystem${headers}\"")
    endblock()
endif()

# --- [CLANG_SETTINGS]

include("${CMAKE_CURRENT_LIST_DIR}/clang.cmake")
