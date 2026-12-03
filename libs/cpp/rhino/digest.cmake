# --- [OPERATIONS] -----------------------------------------------------------------------

file(GLOB headers RELATIVE "${CMAKE_CURRENT_LIST_DIR}" "${CMAKE_CURRENT_LIST_DIR}/*/*.h")
set(manifest "")
foreach(header IN LISTS headers)
    file(SHA256 "${CMAKE_CURRENT_LIST_DIR}/${header}" hash)
    string(APPEND manifest "${hash}  ${header}\n")
endforeach()
string(SHA256 digest "${manifest}")
string(SUBSTRING "${digest}" 0 16 digest)
if(CMAKE_SCRIPT_MODE_FILE)
    execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${digest}" COMMAND_ERROR_IS_FATAL ANY)
endif()
