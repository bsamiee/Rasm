if(APPLE)
    project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "Compute passes on Metal 4 queues, cut to measured commands that leave the display its share of the GPU" LANGUAGES C OBJCXX)
else()
    project(rasm-scheduling DESCRIPTION "Budget, GPU share and patience of paced work, for every language that states them" LANGUAGES C)
endif()

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME}-pace INTERFACE)
target_interface(${PROJECT_NAME}-pace)
target_link_libraries(${PROJECT_NAME}-pace INTERFACE ${package_dependencies})
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_library(${PROJECT_NAME} STATIC pipelines.mm schedule.mm transients.mm)
    target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES outcome.hpp pipelines.hpp schedule.hpp transients.hpp)
    target_link_libraries(${PROJECT_NAME} PUBLIC ${PROJECT_NAME}-pace ${package_dependencies})
    target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
    target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
endif()
