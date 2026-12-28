project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "Run compute passes on Metal 4 queues in measured commands that leave the display its share of the GPU" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME}-abi STATIC ordering.cpp)
set_property(TARGET ${PROJECT_NAME}-abi PROPERTY CXX_VISIBILITY_PRESET default)
target_interface(${PROJECT_NAME}-abi)
target_sources(${PROJECT_NAME}-abi PUBLIC FILE_SET HEADERS FILES ordering.hpp plan.hpp)
target_link_libraries(${PROJECT_NAME}-abi PUBLIC ${package_dependencies})
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_library(${PROJECT_NAME} STATIC pipelines.mm schedule.mm transients.mm)
    target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES outcome.hpp pipelines.hpp schedule.hpp transients.hpp)
    target_link_libraries(${PROJECT_NAME} PUBLIC ${PROJECT_NAME}-abi ${package_dependencies})
    target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
    target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
endif()
