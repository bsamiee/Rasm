project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "Run compute passes on Metal 4 queues in measured commands that leave the display its share of the GPU")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME}-abi STATIC ordering.cpp timing.cpp)
target_interface(${PROJECT_NAME}-abi)
target_sources(${PROJECT_NAME}-abi PUBLIC FILE_SET HEADERS FILES ordering.hpp outcome.hpp plan.hpp timing.hpp)
target_link_libraries(${PROJECT_NAME}-abi PUBLIC rasm-outcomes rasm-shading)
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_library(
        ${PROJECT_NAME}
        STATIC
        clock.m
        draws.mm
        encoding.mm
        operations.mm
        pipelines.mm
        queue.mm
        schedule.mm
        transients.mm
    )
    target_sources(
        ${PROJECT_NAME}
        PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES operations.hpp queue.hpp transients.hpp
        PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES encoding.hpp pipelines.hpp schedule.hpp
    )
    target_link_libraries(${PROJECT_NAME} PUBLIC ${PROJECT_NAME}-abi rasm-outcomes rasm-shading)
    target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
    target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
endif()
