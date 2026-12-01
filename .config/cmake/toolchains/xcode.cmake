include_guard(GLOBAL)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [ASSERTION_SEMANTIC]

string(APPEND CMAKE_CXX_FLAGS_INIT " -fexperimental-library -D_LIBCPP_ASSERTION_SEMANTIC=_LIBCPP_ASSERTION_SEMANTIC_ENFORCE")

# --- [COMMON_SETTINGS]

include("${CMAKE_CURRENT_LIST_DIR}/../toolchain.cmake")
