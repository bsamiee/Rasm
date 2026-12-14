include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [STANDARD_LIBRARIES]

set(llvm_standard_archives libc++experimental.a)
set(llvm_system_libraries -lc++ -lc++abi)
string(APPEND CMAKE_CXX_FLAGS_INIT " \"-isystem${CMAKE_CURRENT_LIST_DIR}/macos\"")

# --- [ASSERTION_SEMANTIC]

string(APPEND CMAKE_CXX_FLAGS_INIT " -D_LIBCPP_ASSERTION_SEMANTIC=_LIBCPP_ASSERTION_SEMANTIC_ENFORCE")

# --- [LLVM_SETTINGS]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
