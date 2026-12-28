project(rasm-outcomes VERSION 0.1.0 DESCRIPTION "Traversals that stop at the first failure, borrowed lookups and visitors")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
