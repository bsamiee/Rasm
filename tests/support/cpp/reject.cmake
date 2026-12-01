# --- [OPERATIONS] -----------------------------------------------------------------------

file(READ "${COMPILE_COMMANDS}" commands)
string(JSON count LENGTH "${commands}")
math(EXPR last "${count} - 1")
foreach(index RANGE ${last})
    string(JSON file GET "${commands}" ${index} file)
    if(file STREQUAL SOURCE)
        string(JSON command GET "${commands}" ${index} command)
        string(JSON directory GET "${commands}" ${index} directory)
    endif()
endforeach()
separate_arguments(arguments NATIVE_COMMAND "${command}")
execute_process(
    COMMAND ${arguments} -D${CASE} -fsyntax-only -Wno-unused-command-line-argument -Xclang -verify -Xclang -verify-ignore-unexpected=note
    WORKING_DIRECTORY "${directory}"
    COMMAND_ERROR_IS_FATAL ANY
)
