project(rasm-simulation VERSION 0.1.0 DESCRIPTION "Fluid, fire, wave, and particle solvers behind a C interface that divides its work into short command buffers" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")
include(GNUInstallDirs)

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB interface CONFIGURE_DEPENDS "*.h")
file(GLOB private_headers CONFIGURE_DEPENDS "*.hpp")
file(GLOB implementations CONFIGURE_DEPENDS "*.mm")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED ${implementations})
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS BASE_DIRS ../../.. FILES ${interface} ../environment/clouds.h ../environment/fire.h ../environment/sky.h ../environment/volumes.h ../../scheduling/pace.h
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../../.. FILES ${private_headers}
)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-effects-layouts PRIVATE rasm-scheduling)
target_link_options(${PROJECT_NAME} PRIVATE "LINKER:-exported_symbol,_simulation_*")
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)

# --- [SHADERS]

target_metallib(
    ${PROJECT_NAME}
    SOURCES
        combustion.metal
        fluids.metal
        neighbor_grid.metal
        ocean.metal
        particles.metal
        picture.metal
        potential.metal
        pressure.metal
        waves.metal
        ../environment/clouds.metal
        ../environment/fire.metal
        ../environment/sky.metal
        ../environment/volumes.metal
    INCLUDE_TARGETS rasm-effects-layouts
)

# --- [INSTALL] --------------------------------------------------------------------------

install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.metallib" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
