project(rasm-materials-looks DESCRIPTION "Picture and measure every material the library ships")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(WebP CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(${PROJECT_NAME} looks.cpp)
set_target_properties(${PROJECT_NAME} PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}")
target_link_libraries(
    ${PROJECT_NAME}
    PRIVATE glaze::glaze magic_enum::magic_enum rasm-imaging rasm-materials-processor rasm-outcomes rasm-scheduling-abi WebP::webp
)

# --- [PICTURES] -------------------------------------------------------------------------

if(CMAKE_BUILD_TYPE STREQUAL "Release")
    get_target_property(shaders rasm-materials-processor LOWERED_SHADERS)
    set(looks "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.json")
    set(sources "${CMAKE_CURRENT_BINARY_DIR}/sources.sha256")
    add_custom_command(
        OUTPUT "${looks}"
        COMMAND "${CMAKE_COMMAND}" -E sha256sum ${shaders} "${CMAKE_CURRENT_SOURCE_DIR}/looks.cpp" > "${sources}"
        COMMAND ${PROJECT_NAME} "${looks}" "${sources}"
        DEPENDS ${shaders} looks.cpp ${PROJECT_NAME}
        USES_TERMINAL
        VERBATIM
    )
    add_custom_target(${PROJECT_NAME}_pictures DEPENDS "${looks}")
endif()
