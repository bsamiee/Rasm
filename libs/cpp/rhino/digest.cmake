# --- [OPERATIONS] -----------------------------------------------------------------------

file(GLOB faces RELATIVE "${CMAKE_CURRENT_LIST_DIR}" "${CMAKE_CURRENT_LIST_DIR}/*/*.h")
set(manifest "")
foreach(face IN LISTS faces)
    file(SHA256 "${CMAKE_CURRENT_LIST_DIR}/${face}" hash)
    string(APPEND manifest "${hash}  ${face}\n")
endforeach()
string(SHA256 digest "${manifest}")
string(SUBSTRING "${digest}" 0 16 digest)
execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${digest}" COMMAND_ERROR_IS_FATAL ANY)
