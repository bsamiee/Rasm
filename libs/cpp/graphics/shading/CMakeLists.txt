project(rasm-shading VERSION 0.1.0 DESCRIPTION "Compute light, color, fields, noise, sampling and geometry with one set of functions in C and in Metal shaders")
include(listing/listing.cmake)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp")
file(GLOB generator CONFIGURE_DEPENDS "listing/*")
add_library(${PROJECT_NAME} STATIC ${units})
target_interface(${PROJECT_NAME})
target_sources(${PROJECT_NAME} INTERFACE FILE_SET listing TYPE SOURCES BASE_DIRS ../.. FILES ${generator})
target_link_libraries(${PROJECT_NAME} PRIVATE "$<BUILD_LOCAL_INTERFACE:rasm-outcomes>")
