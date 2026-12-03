# --- [OPERATIONS] -----------------------------------------------------------------------

foreach(kind IN ITEMS codemodel-v2 cmakeFiles-v1 toolchains-v1 cache-v2)
    file(WRITE "${CMAKE_BINARY_DIR}/.cmake/api/v1/query/client-nx-cmake/${kind}" "")
endforeach()
file(WRITE "$ENV{NX_CMAKE_RECORD}" "${CMAKE_BINARY_DIR}")
