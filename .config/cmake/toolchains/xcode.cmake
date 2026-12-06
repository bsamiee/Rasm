include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [ASSERTION_SEMANTIC]

string(APPEND CMAKE_CXX_FLAGS_INIT " -fexperimental-library -D_LIBCPP_ASSERTION_SEMANTIC=_LIBCPP_ASSERTION_SEMANTIC_ENFORCE")

# --- [CLANG_SETTINGS]

include("${CMAKE_CURRENT_LIST_DIR}/clang.cmake")
