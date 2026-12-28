project(rasm-emulation VERSION 0.1.0 DESCRIPTION "Compile Metal shaders as C++ and run them on a processor, without a Mac or a GPU")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_CURRENT_SOURCE_DIR}/lower.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB libraries CONFIGURE_DEPENDS metal_* simd/*.h)
file(GLOB_RECURSE stand_ins CONFIGURE_DEPENDS host/*.h)
string(TOLOWER "${CMAKE_SYSTEM_NAME}" system)
add_library(
    ${PROJECT_NAME}
    STATIC
    formats.cpp
    groups.cpp
    kernel.cpp
    memory/${system}.cpp
    memory/bytes.cpp
    plans.cpp
    raster.cpp
)
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES formats.hxx groups.h image.hxx kernel.hxx memory/bytes.hxx plans.hxx raster.hxx surface.h
    INTERFACE
        FILE_SET metal
            TYPE SOURCES
            BASE_DIRS ../..
            FILES MetalPerformancePrimitives/MetalPerformancePrimitives.h SwiftUI/SwiftUI_Metal.h dispatch.hxx kernels.awk language.rsp lower.cmake lower.sed lower.sh ${libraries}
)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-parameters rasm-scheduling-abi rasm-shading PRIVATE rasm-outcomes)

# --- [METAL_HOST_CODE]

add_library(${PROJECT_NAME}-scheduling STATIC host/objects.cpp host/scheduling.cpp)
target_sources(${PROJECT_NAME}-scheduling INTERFACE FILE_SET stand_ins TYPE SOURCES BASE_DIRS ../.. FILES ${stand_ins})
target_include_directories(
    ${PROJECT_NAME}-scheduling
    SYSTEM
    BEFORE
    PUBLIC "$<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/host>" "$<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}/graphics/emulation/host>"
)
target_compile_options(${PROJECT_NAME}-scheduling PUBLIC "$<$<COMPILE_LANGUAGE:CXX>:-fdeclspec>")
target_metal_host_sources(${PROJECT_NAME}-scheduling ../scheduling/operations.mm)
target_link_libraries(${PROJECT_NAME}-scheduling PUBLIC ${PROJECT_NAME} rasm-outcomes rasm-scheduling-abi)
