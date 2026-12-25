project(rasm-simulation VERSION 0.1.0 DESCRIPTION "Fluid, fire, wave, and particle solvers behind a C interface that divides its work into short command buffers" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")
include(GNUInstallDirs)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED fluids.mm neighbor_grid.mm particles.mm simulation.mm waves.mm)
target_sources(
    ${PROJECT_NAME}
    PUBLIC
        FILE_SET HEADERS
            BASE_DIRS ../../..
            FILES
                ../../scheduling/pace.h
                ../environment/fire.h
                combustion.h
                domain.h
                fluids.h
                neighbor_grid.h
                particles.h
                simulation.h
                waves.h
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../../.. FILES fluids.hpp simulation.hpp
)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-effects-layouts rasm-scheduling)
target_link_options(${PROJECT_NAME} PRIVATE "LINKER:-exported_symbol,_simulation_*")
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)
target_metallib(${PROJECT_NAME} INCLUDE_TARGETS rasm-effects-layouts)

# --- [INSTALL] --------------------------------------------------------------------------

install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.metallib" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
