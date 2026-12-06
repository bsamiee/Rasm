# --- [OPERATIONS] -----------------------------------------------------------------------

foreach(kind IN ITEMS codemodel-v2 cmakeFiles-v1 toolchains-v1 cache-v2)
    file(WRITE "${CMAKE_BINARY_DIR}/.cmake/api/v1/query/client-nx-cpp/${kind}" "")
endforeach()
string(JSON folder STRING_ENCODE "${CMAKE_BINARY_DIR}")
string(JSON preset STRING_ENCODE "$ENV{NX_CPP_PRESET}")
file(WRITE "$ENV{NX_CPP_RECORD}" "{\"preset\":${preset},\"folder\":${folder}}")
