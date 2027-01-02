project(rasm-materials-looks DESCRIPTION "Picture and measure every material the library ships")

if(DEFINED ENV{PICTURE_ROOT})
    add_custom_target(
        ${PROJECT_NAME}_pictures
        COMMAND "${CMAKE_COMMAND}" -E copy_directory "$ENV{PICTURE_ROOT}/${PROJECT_NAME}" "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}"
        VERBATIM
    )
    return()
endif()

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(WebP CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(${PROJECT_NAME} main.cpp)
set_target_properties(${PROJECT_NAME} PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}")
target_link_libraries(
    ${PROJECT_NAME}
    PRIVATE glaze::glaze rasm-imaging rasm-materials-processor rasm-outcomes rasm-parameters rasm-scheduling-abi rasm-shading WebP::webp
)

if(CMAKE_BUILD_TYPE STREQUAL "Release")
    get_target_property(shaders rasm-materials-processor LOWERED_SHADERS)
    get_property(units TARGET rasm-materials-processor PROPERTY SOURCES)
    get_property(host TARGET rasm-materials-processor PROPERTY SOURCE_SET_metal_host)
    list(FILTER units INCLUDE REGEX "[.]cpp$")
    list(APPEND units ${host} "${CMAKE_CURRENT_SOURCE_DIR}/main.cpp")
    included_headers(headers ${units})
    set(inputs ${shaders} ${units} ${headers})
    set(looks "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.json")
    set(sources "${CMAKE_CURRENT_BINARY_DIR}/sources.sha256")
    add_custom_command(
        OUTPUT "${looks}"
        COMMAND "${CMAKE_COMMAND}" -E sha256sum ${inputs} > "${sources}"
        COMMAND ${PROJECT_NAME} "${looks}" "${sources}" ${PICTURE_SHARE}
        DEPENDS ${inputs} ${PROJECT_NAME}
        USES_TERMINAL
        VERBATIM
    )
    add_custom_target(${PROJECT_NAME}_pictures DEPENDS "${looks}")
endif()
