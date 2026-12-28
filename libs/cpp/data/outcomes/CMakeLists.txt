project(rasm-outcomes VERSION 0.1.0 DESCRIPTION "Traversals that stop at the first failure, borrowed lookups and visitors" LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-outcomes INTERFACE)
target_compile_features(rasm-outcomes INTERFACE cxx_std_26)
target_sources(rasm-outcomes INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES borrowed.hpp overloaded.hpp traversal.hpp)
