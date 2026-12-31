project(rasm-materials VERSION 0.1.0 DESCRIPTION "Form procedural materials from stages, then bake them to textures or sample them at points, on the GPU or the processor, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(cavalier-contours CONFIG REQUIRED GLOBAL)
find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(utf8proc CONFIG REQUIRED GLOBAL)

if(TARGET rasm-scheduling)
    include(metallib)
endif()

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB_RECURSE portable CONFIGURE_DEPENDS "*.cpp")
file(GLOB_RECURSE processor CONFIGURE_DEPENDS "processor/*.cpp")
list(REMOVE_ITEM portable ${processor})
file(GLOB_RECURSE metal_host CONFIGURE_DEPENDS "*.mm")
set(shared_host ${metal_host})
list(FILTER shared_host EXCLUDE REGEX "/(opening|scene)\\.mm$")
get_target_property(imaging rasm-imaging SOURCE_SET_kernels)
set(relief ${imaging})
list(FILTER relief INCLUDE REGEX "/(potentials/|relief/|filters/distance_transform[.])")
list(FILTER imaging INCLUDE REGEX "/(print/|analysis/(stripes|sorting)[.]|color/dither[.])")
get_target_property(preparation rasm-shading SOURCE_SET_kernels)
get_target_property(ordering rasm-scheduling-abi SOURCE_SET_kernels)

# --- [TARGETS] --------------------------------------------------------------------------

set(libraries ${PROJECT_NAME}-processor)
if(TARGET rasm-scheduling)
    add_library(${PROJECT_NAME} SHARED ${portable})
    list(APPEND libraries ${PROJECT_NAME})
endif()
add_library(${PROJECT_NAME}-processor SHARED ${portable})
foreach(library IN LISTS libraries)
    target_interface(${library} SHADER_FUNCTIONS fields/stages.metal)
    target_exports(${library} material_)
    target_link_libraries(
        ${library}
        PRIVATE
            "$<BUILD_LOCAL_INTERFACE:rasm-meshes-objects>"
            cavalier-contours::cavalier-contours
            glaze::glaze
            magic_enum::magic_enum
            rasm-imaging
            rasm-outcomes
            rasm-parameters
            rasm-scheduling-abi
            rasm-shading
            rasm-vector
            utf8proc::utf8proc
    )
    install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${library}.json" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
endforeach()
get_property(kernels TARGET ${PROJECT_NAME}-processor PROPERTY SOURCE_SET_kernels)
get_property(functions TARGET ${PROJECT_NAME}-processor PROPERTY SOURCE_SET_shader_functions)

# --- [PROCESSOR]

set(lowered
    ${kernels}
    ${ordering}
    ${relief}
    ${imaging}
    ${preparation}
)
list(FILTER lowered EXCLUDE REGEX "/materials/scene\\.metal$")
target_compile_options(${PROJECT_NAME}-processor PRIVATE "$<$<CONFIG:Debug>:-Og>")
target_sources(${PROJECT_NAME}-processor PRIVATE ${processor} PUBLIC FILE_SET HEADERS FILES processor/printing.h)
target_metal_host_sources(${PROJECT_NAME}-processor ${shared_host})
target_metal_sources(${PROJECT_NAME}-processor SOURCES ${lowered} FUNCTIONS ${PROJECT_NAME}-processor INCLUDES "${native_include_root}")
target_link_libraries(${PROJECT_NAME}-processor PRIVATE rasm-scheduling-processor)
interface_digest(${PROJECT_NAME}-processor)
set(listing "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}-processor.json")
package_listing("${listing}" INTERFACE_DIGEST "${interface_digest}" DIGEST "${interface_digest}" PACKAGES "${CMAKE_CURRENT_SOURCE_DIR}" FROM graphics/shading DEPENDS ${kernels} ${functions})
set_source_files_properties(processor/opening.cpp PROPERTIES OBJECT_DEPENDS "${listing}" COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")

# --- [METAL]

if(TARGET rasm-scheduling)
    target_sources(${PROJECT_NAME} PRIVATE ${metal_host})
    target_link_libraries(${PROJECT_NAME} PRIVATE rasm-reconstruction-frames rasm-scheduling)
    target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)
    set(stages "")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${kernels})
    foreach(kernel IN LISTS kernels)
        file(STRINGS "${kernel}" stated REGEX "^MATERIAL_(STAGE|LOSS|BREAK)\\(" LIMIT_COUNT 1)
        if(stated)
            list(APPEND stages "${kernel}")
        endif()
    endforeach()
    target_metal_archive(${PROJECT_NAME} FROM pipelines.jq TIMINGS compilation.tsv SOURCES ${kernels} ${functions})
    target_metallib(
        ${PROJECT_NAME}
        INTERFACE interface.h ${stages}
        FROM graphics/shading
        KERNELS ${PROJECT_NAME} rasm-reconstruction rasm-scheduling-abi rasm-shading
        SOURCES ${relief}
        OPTIONS -fno-strict-aliasing
        INCLUDE_TARGETS rasm-imaging rasm-viewport
    )
endif()
