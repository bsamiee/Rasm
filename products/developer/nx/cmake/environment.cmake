cmake_minimum_required(VERSION 4.5)

# --- [IDENTITY] -------------------------------------------------------------------------

if(TOOLCHAIN)
    include("${CMAKE_CURRENT_LIST_DIR}/compiler.cmake")
endif()
set(identity "${release}")
foreach(compiler IN LISTS compilers)
    string(APPEND identity "${${compiler}}\n")
endforeach()
foreach(file IN LISTS READS)
    file(SHA256 "${file}" digest)
    string(APPEND identity "${digest}\n")
endforeach()
string(SHA256 identity "${identity}")
set(ENV{CMAKE_SYSTEM_ENVIRONMENT_ACTION} REFRESH)
set(ENV{CMAKE_SYSTEM_ENVIRONMENT_ID} "${identity}")

# --- [COMMAND] --------------------------------------------------------------------------

set(command "")
set(stated FALSE)
math(EXPR last "${CMAKE_ARGC} - 1")
foreach(index RANGE ${last})
    if(stated)
        string(APPEND command " \"\${CMAKE_ARGV${index}}\"")
    elseif(CMAKE_ARGV${index} STREQUAL "--")
        set(stated TRUE)
    endif()
endforeach()
cmake_language(EVAL CODE "execute_process(COMMAND${command} COMMAND_ERROR_IS_FATAL ANY)")
