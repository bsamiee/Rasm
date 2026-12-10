# --- [OPERATIONS] -----------------------------------------------------------------------

function(interface_digest output)
    set(root "${CMAKE_CURRENT_SOURCE_DIR}")
    if(DEFINED interface_root)
        set(root "${interface_root}")
    endif()
    set(headers ${ARGN})
    list(SORT headers)
    set(manifest "")
    foreach(header IN LISTS headers)
        cmake_path(ABSOLUTE_PATH header NORMALIZE OUTPUT_VARIABLE absolute)
        cmake_path(RELATIVE_PATH absolute BASE_DIRECTORY "${root}" OUTPUT_VARIABLE relative)
        file(SHA256 "${absolute}" hash)
        string(APPEND manifest "${hash}  ${relative}\n")
    endforeach()
    string(SHA256 digest "${manifest}")
    string(SUBSTRING "${digest}" 0 16 digest)
    set(${output} "${digest}" PARENT_SCOPE)
endfunction()

# --- [COMPOSITION] ----------------------------------------------------------------------

if(CMAKE_SCRIPT_MODE_FILE)
    interface_digest(digest ${interface_headers})
    execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${digest}" COMMAND_ERROR_IS_FATAL ANY)
endif()
