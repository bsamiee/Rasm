project(rasm-outcomes VERSION 0.1.0 DESCRIPTION "Chain steps over std::expected and std::optional, and walk rows up to the first one that fails")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
