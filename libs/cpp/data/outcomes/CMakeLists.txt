project(rasm-outcomes VERSION 0.1.0 DESCRIPTION "Steps over values that can be absent or refused, from one condition to a stream of rows")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
