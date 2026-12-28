# --- [TESTS] ----------------------------------------------------------------------------

execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env DYLD_PRINT_LIBRARIES=1 "${client}"
    RESULT_VARIABLE result
    OUTPUT_VARIABLE output
    ERROR_VARIABLE loaded
)
if(NOT result STREQUAL "0")
    message(FATAL_ERROR "Client of the installed package failed (${result}):\n${output}\n${loaded}")
endif()

foreach(library IN LISTS libraries)
    string(FIND "${loaded}" " ${library}\n" found)
    if(found EQUAL -1)
        message(FATAL_ERROR "Expected dyld to load ${library}. Actual images:\n${loaded}")
    endif()
endforeach()
