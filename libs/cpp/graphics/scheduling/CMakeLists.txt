project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "Run compute passes on Metal 4 queues in measured commands that leave the display its share of the GPU")
include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME}-abi STATIC ordering.cpp pace.cpp plan.cpp)
target_interface(${PROJECT_NAME}-abi)
target_limits(${PROJECT_NAME}-abi graphics/shading)
target_sources(
    ${PROJECT_NAME}-abi
    PUBLIC FILE_SET HEADERS FILES limits.hpp ordering.hpp outcome.hpp pace.hpp plan.hpp
)
target_link_libraries(${PROJECT_NAME}-abi PUBLIC rasm-outcomes rasm-shading)
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_library(
        ${PROJECT_NAME}
        STATIC
        clock.m
        encoding.mm
        operations.mm
        pipelines.mm
        queue.mm
        transients.mm
    )
    target_sources(
        ${PROJECT_NAME}
        PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES queue.hpp transients.hpp
        PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES encoding.hpp pipelines.hpp
    )
    target_link_libraries(${PROJECT_NAME} PUBLIC ${PROJECT_NAME}-abi rasm-outcomes rasm-shading)
    target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
    target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
endif()
