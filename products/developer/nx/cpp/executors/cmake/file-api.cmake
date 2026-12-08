# --- [OPERATIONS] -----------------------------------------------------------------------

foreach(query $ENV{NX_CPP_QUERIES})
    file(WRITE "${CMAKE_BINARY_DIR}/.cmake/api/v1/query/${query}" "")
endforeach()
string(JSON folder STRING_ENCODE "${CMAKE_BINARY_DIR}")
string(JSON preset STRING_ENCODE "$ENV{NX_CPP_PRESET}")
file(WRITE "$ENV{NX_CPP_RECORD}" "{\"preset\":${preset},\"folder\":${folder}}")
