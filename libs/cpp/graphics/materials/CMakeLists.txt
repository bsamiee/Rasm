project(rasm-materials VERSION 0.1.0 DESCRIPTION "Form procedural materials from stages, then bake them to textures or sample them at points, on the GPU or the processor, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(cavalier-contours CONFIG REQUIRED GLOBAL)
find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(utf8proc CONFIG REQUIRED GLOBAL)
find_package(WebP CONFIG REQUIRED GLOBAL)
include(listing.cmake)

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB_RECURSE portable CONFIGURE_DEPENDS "*.cpp")
list(FILTER portable EXCLUDE REGEX "/(looks[.]cpp$|processor/)")
file(GLOB_RECURSE metal_host CONFIGURE_DEPENDS "*.mm")
set(shared_host ${metal_host})
list(FILTER shared_host EXCLUDE REGEX "/(opening|recording|scene)\\.mm$")
get_target_property(relief rasm-imaging SOURCE_SET_kernels)
list(FILTER relief INCLUDE REGEX "/(relief/(erosion|heights|outlines|regions|sky_view|transport)|filters/distance_transform)\\.metal$")
get_target_property(preparation rasm-shading SOURCE_SET_kernels)
list(FILTER preparation INCLUDE REGEX "/fields/preparation\\.metal$")
get_target_property(ordering rasm-scheduling-abi SOURCE_SET_kernels)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME}-processor SHARED ${portable})
set(libraries ${PROJECT_NAME}-processor)
if(TARGET rasm-scheduling)
    add_library(${PROJECT_NAME} SHARED ${portable})
    list(APPEND libraries ${PROJECT_NAME})
endif()
foreach(library IN LISTS libraries)
    target_interface(${library})
    target_exports(${library} material_)
    target_sources(${library} INTERFACE FILE_SET documents TYPE SOURCES BASE_DIRS ../.. FILES ${listing_documents} listing.jq)
    target_link_libraries(
        ${library}
        PUBLIC rasm-imaging rasm-meshes rasm-scheduling-abi rasm-shading rasm-vector rasm-viewport
        PRIVATE cavalier-contours::cavalier-contours glaze::glaze magic_enum::magic_enum rasm-outcomes utf8proc::utf8proc
    )
    install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${library}.json" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
endforeach()
get_target_property(kernels ${PROJECT_NAME}-processor SOURCE_SET_kernels)

# --- [PROCESSOR]

set(lowered ${kernels} ${ordering} ${relief} ${preparation})
list(FILTER lowered EXCLUDE REGEX "/materials/scene\\.metal$")
target_sources(${PROJECT_NAME}-processor PRIVATE processor/opening.cpp processor/refusals.cpp)
target_metal_host_sources(${PROJECT_NAME}-processor ${shared_host})
target_metal_sources(${PROJECT_NAME}-processor SOURCES ${lowered} INCLUDES "${CMAKE_SOURCE_DIR}/libs/cpp")
target_link_libraries(${PROJECT_NAME}-processor PRIVATE rasm-emulation-scheduling)
interface_digest(${PROJECT_NAME}-processor)
set(listing "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}-processor.json")
material_listing("${listing}" "${interface_digest}" "${interface_digest}")
set_source_files_properties(processor/opening.cpp PROPERTIES OBJECT_DEPENDS "${listing}" COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")
set_source_files_properties(processor/refusals.cpp PROPERTIES SKIP_LINTING ON COMPILE_OPTIONS "-Wno-unused-parameter")

# --- [LOOKS]

add_executable(${PROJECT_NAME}-looks looks.cpp)
set_target_properties(${PROJECT_NAME}-looks PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}")
target_link_libraries(
    ${PROJECT_NAME}-looks
    PRIVATE glaze::glaze magic_enum::magic_enum ${PROJECT_NAME}-processor rasm-imaging rasm-outcomes rasm-scheduling-abi WebP::webp
)
get_target_property(shaders ${PROJECT_NAME}-processor LOWERED_SHADERS)
set(looks "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}-looks")
add_custom_command(
    OUTPUT "${looks}.json"
    COMMAND "${CMAKE_COMMAND}" -E sha256sum ${shaders} "${CMAKE_CURRENT_SOURCE_DIR}/looks.cpp" > "${CMAKE_CURRENT_BINARY_DIR}/shaders.sha256"
    COMMAND ${PROJECT_NAME}-looks "${looks}.json" "${CMAKE_CURRENT_BINARY_DIR}/shaders.sha256"
    DEPENDS ${shaders} looks.cpp ${PROJECT_NAME}-looks
    USES_TERMINAL
    VERBATIM
)
set(shipped "")
if(CMAKE_BUILD_TYPE STREQUAL "Release")
    set(shipped ALL)
    install(FILES "${looks}.json" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
    install(DIRECTORY "${looks}" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
endif()
add_custom_target(${PROJECT_NAME}_looks ${shipped} DEPENDS "${looks}.json")

# --- [METAL]

if(TARGET rasm-scheduling)
    include(metallib)
    target_sources(${PROJECT_NAME} PRIVATE ${metal_host})
    target_link_libraries(${PROJECT_NAME} PRIVATE rasm-reconstruction-frames rasm-scheduling)
    target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)
    material_stages(stages ${kernels})
    target_metallib(
        ${PROJECT_NAME}
        LISTING material_listing
        INTERFACE interface.h ${stages}
        SOURCES ${kernels} ${ordering} ${relief} ${preparation}
        INCLUDE_TARGETS ${PROJECT_NAME} rasm-imaging rasm-viewport
        OPTIONS -mllvm -inline-threshold=1000000
    )
endif()
