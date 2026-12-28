include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [COMPILER_TOOLS]

function(find_tool variable driver name)
    if(${variable})
        return()
    endif()
    execute_process(COMMAND "${driver}" "-print-prog-name=${name}${CMAKE_HOST_EXECUTABLE_SUFFIX}" OUTPUT_VARIABLE path OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    file(REAL_PATH "${path}" resolved)
    cmake_path(GET resolved PARENT_PATH directory)
    find_program(tool NAMES "${name}" HINTS "${directory}" NO_DEFAULT_PATH NO_CACHE REQUIRED)
    set(${variable} "${tool}" PARENT_SCOPE)
endfunction()
if(NOT CMAKE_CXX_COMPILER)
    find_program(toolchain_driver NAMES clang++ NO_CACHE REQUIRED)
endif()
find_tool(CMAKE_CXX_COMPILER "${toolchain_driver}" clang++)
find_tool(CMAKE_C_COMPILER "${CMAKE_CXX_COMPILER}" clang)
find_tool(CMAKE_AR "${CMAKE_CXX_COMPILER}" llvm-ar)
find_tool(CMAKE_RANLIB "${CMAKE_CXX_COMPILER}" llvm-ranlib)

# --- [RUNTIME_SELECTION]

if(DEFINED CMAKE_SYSTEM_NAME AND CMAKE_SYSTEM_NAME)
    set(toolchain_system "${CMAKE_SYSTEM_NAME}")
else()
    set(toolchain_system "${CMAKE_HOST_SYSTEM_NAME}")
endif()
if(NOT DEFINED llvm_standard_archives)
    set(llvm_standard_archives libc++experimental.a libc++.a)
    set(llvm_system_libraries -lc++abi)
    if(NOT toolchain_system STREQUAL "Darwin")
        list(APPEND llvm_standard_archives libc++abi.a)
        set(llvm_system_libraries "")
    endif()
endif()

# --- [PLATFORM_FLAGS]

if(toolchain_system STREQUAL "Darwin" AND NOT "address" IN_LIST TOOLCHAIN_SANITIZERS)
    set(CMAKE_LINKER_TYPE LLD CACHE STRING "Linker for native targets")
endif()
if(toolchain_system STREQUAL "Linux")
    set(CMAKE_POSITION_INDEPENDENT_CODE ON)
    foreach(language IN ITEMS C CXX)
        foreach(config IN ITEMS DEBUG RELWITHDEBINFO RELEASE)
            string(APPEND CMAKE_${language}_FLAGS_${config}_INIT " -glldb")
        endforeach()
    endforeach()
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_EXE_LINKER_FLAGS_INIT CMAKE_SHARED_LINKER_FLAGS_INIT CMAKE_MODULE_LINKER_FLAGS_INIT)
        list(JOIN llvm_standard_archives ":" hidden)
        foreach(kind IN ITEMS EXE SHARED MODULE)
            string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " -static-libgcc -Wl,--exclude-libs,${hidden}")
        endforeach()
    endblock()
endif()

if(toolchain_system STREQUAL "Windows")
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
endif()

# --- [STANDARD_LIBRARIES]

if(NOT toolchain_system STREQUAL "Windows")
    string(APPEND CMAKE_CXX_FLAGS_INIT " -fexperimental-library")
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_CXX_STANDARD_LIBRARIES_INIT)
        if(toolchain_system STREQUAL "Darwin")
            set(loaded "-Wl,-load_hidden,")
        else()
            set(loaded "")
        endif()
        set(standard -nostdlib++)
        foreach(archive IN LISTS llvm_standard_archives)
            execute_process(COMMAND "${CMAKE_CXX_COMPILER}" "-print-file-name=${archive}" OUTPUT_VARIABLE path OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
            cmake_path(NORMAL_PATH path)
            if(NOT IS_ABSOLUTE "${path}" OR NOT EXISTS "${path}")
                message(FATAL_ERROR "${CMAKE_CXX_COMPILER} could not locate ${archive}")
            endif()
            list(APPEND standard "\"${loaded}${path}\"")
        endforeach()
        list(APPEND standard ${llvm_system_libraries})
        list(JOIN standard " " CMAKE_CXX_STANDARD_LIBRARIES_INIT)
    endblock()
endif()

# --- [BASE_TOOLCHAIN]

include("${CMAKE_CURRENT_LIST_DIR}/clang.cmake")
