project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "State the passes of a GPU operation as a plan, and run them on a Metal 4 queue in measured commands that leave the display its share")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME}-abi STATIC ${plans})
target_interface(${PROJECT_NAME}-abi)
target_limits(${PROJECT_NAME}-abi graphics/shading)
target_sources(
    ${PROJECT_NAME}-abi
    PUBLIC FILE_SET HEADERS FILES limits.hpp ordering.hpp outcome.hpp pace.hpp plan.hpp
)
target_link_libraries(${PROJECT_NAME}-abi PUBLIC rasm-outcomes rasm-shading)
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    file(GLOB units CONFIGURE_DEPENDS "*.m" "*.mm")
    add_library(${PROJECT_NAME} STATIC ${units})
    target_sources(
        ${PROJECT_NAME}
        PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES queue.hpp transients.hpp
        PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES encoding.hpp pipelines.hpp
    )
    target_link_libraries(${PROJECT_NAME} PUBLIC ${PROJECT_NAME}-abi rasm-outcomes rasm-shading)
    target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
    target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
endif()
