project(rasm-expressions VERSION 0.1.0 DESCRIPTION "Compile a mathematical expression once and evaluate it over named numbers, texts and vectors, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(exprtk CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} SHARED ${units})
target_interface(${PROJECT_NAME})
target_compile_definitions(
    ${PROJECT_NAME}
    PRIVATE exprtk_disable_enhanced_features exprtk_disable_rtl_io exprtk_disable_rtl_io_file exprtk_disable_rtl_vecops exprtk_enable_range_runtime_checks
)
target_link_libraries(${PROJECT_NAME} PRIVATE exprtk::exprtk rasm-outcomes rasm-parameters)
target_exports(${PROJECT_NAME} expression_)
