project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "State the passes of a GPU operation as a plan, and run them on a Metal 4 queue in measured commands that leave the display its share")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME}-abi STATIC ${plans})
target_interface(${PROJECT_NAME}-abi)
target_sources(
    ${PROJECT_NAME}-abi
    PUBLIC FILE_SET HEADERS FILES errors.hxx limits.hxx ordering.hxx pace.hxx plan.hxx
)
target_link_libraries(${PROJECT_NAME}-abi PUBLIC rasm-outcomes rasm-parameters rasm-shading)

# --- [PROCESSOR]

file(GLOB processor CONFIGURE_DEPENDS processor/*.cpp)
file(GLOB_RECURSE stand_ins CONFIGURE_DEPENDS processor/host/*.h)
set_source_files_properties(${stand_ins} PROPERTIES LANGUAGE CXX)
add_library(${PROJECT_NAME}-processor STATIC ${processor})
target_sources(
    ${PROJECT_NAME}-processor
    PUBLIC FILE_SET HEADERS BASE_DIRS "${native_include_root}" FILES processor/plans.hxx queue.hxx transients.hxx
    PRIVATE FILE_SET host TYPE HEADERS BASE_DIRS processor/host FILES ${stand_ins}
    INTERFACE FILE_SET stand_ins TYPE SOURCES BASE_DIRS "${native_include_root}" FILES ${stand_ins}
)
target_include_directories(
    ${PROJECT_NAME}-processor
    SYSTEM
    BEFORE
    PUBLIC "$<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/processor/host>" "$<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}/graphics/scheduling/processor/host>"
)
target_compile_options(${PROJECT_NAME}-processor PUBLIC "$<$<COMPILE_LANGUAGE:CXX>:-fdeclspec>")
target_metal_host_sources(${PROJECT_NAME}-processor operations.mm)
target_link_libraries(${PROJECT_NAME}-processor PUBLIC rasm-emulation rasm-outcomes ${PROJECT_NAME}-abi)

# --- [METAL]

if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    file(GLOB units CONFIGURE_DEPENDS "*.m" "*.mm")
    add_library(${PROJECT_NAME} STATIC ${units})
    set_target_properties(${PROJECT_NAME} PROPERTIES OBJC_VISIBILITY_PRESET default OBJCXX_VISIBILITY_PRESET default)
    target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS BASE_DIRS "${native_include_root}" FILES queue.hxx transients.hxx)
    target_link_libraries(${PROJECT_NAME} PUBLIC ${PROJECT_NAME}-abi rasm-outcomes rasm-parameters rasm-shading)
    target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
    target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
endif()
