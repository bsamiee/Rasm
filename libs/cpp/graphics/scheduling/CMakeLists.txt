project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "Compute passes on Metal 4 queues, cut to measured commands that leave the display its share of the GPU" LANGUAGES OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set(package_dependencies rasm-pacing rasm-shading)
add_library(${PROJECT_NAME} STATIC pipelines.mm schedule.mm transients.mm)
target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES outcome.hpp pipelines.hpp schedule.hpp transients.hpp)
target_link_libraries(${PROJECT_NAME} PUBLIC ${package_dependencies})
target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
