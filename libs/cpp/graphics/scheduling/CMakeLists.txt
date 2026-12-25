project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "Compute passes on Metal 4 queues, cut to measured commands that leave the display its share of the GPU" LANGUAGES OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC pipelines.mm records.mm schedule.mm transients.mm)
target_sources(
    ${PROJECT_NAME}
    PUBLIC
        FILE_SET HEADERS BASE_DIRS ../.. FILES outcome.hpp pace.h pipelines.hpp records.hpp schedule.hpp transients.hpp
    INTERFACE
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap
)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-shading)
target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
