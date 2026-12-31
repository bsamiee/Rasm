project(rasm-scheduling VERSION 0.1.0 DESCRIPTION "State the passes of a GPU operation as a plan, and run them on a Metal 4 queue in measured commands that leave the display its share")

# --- [TARGETS] --------------------------------------------------------------------------

set(host objects.hxx queue.hxx transients.hxx)

# --- [ABI]

file(GLOB plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME}-abi STATIC ${plans})
target_interface(${PROJECT_NAME}-abi)
target_sources(
    ${PROJECT_NAME}-abi
    PUBLIC FILE_SET HEADERS FILES errors.hxx limits.hxx ordering.hxx pace.hxx plan.hxx
)
target_link_libraries(${PROJECT_NAME}-abi PUBLIC rasm-outcomes rasm-parameters rasm-shading)

# --- [METAL]

if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    file(GLOB units CONFIGURE_DEPENDS "*.mm")
    add_library(${PROJECT_NAME} STATIC ${units})
    set_target_properties(${PROJECT_NAME} PROPERTIES OBJC_VISIBILITY_PRESET default OBJCXX_VISIBILITY_PRESET default)
    target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS BASE_DIRS "${native_include_root}" FILES ${host})
    target_link_libraries(${PROJECT_NAME} PUBLIC ${PROJECT_NAME}-abi rasm-outcomes rasm-parameters rasm-shading)
    target_frameworks(${PROJECT_NAME} PUBLIC Foundation Metal)
    target_frameworks(${PROJECT_NAME} PRIVATE IOSurface)
endif()

# --- [PROCESSOR]

file(GLOB processor CONFIGURE_DEPENDS processor/*.cpp)
add_library(${PROJECT_NAME}-processor STATIC ${processor})
target_sources(${PROJECT_NAME}-processor PUBLIC FILE_SET HEADERS BASE_DIRS "${native_include_root}" FILES ${host} processor/metal/objects.hxx processor/plans.hxx)
target_compile_options(${PROJECT_NAME}-processor PUBLIC "$<$<COMPILE_LANGUAGE:CXX>:-fdeclspec>")
target_metal_host_sources(${PROJECT_NAME}-processor operations.mm)
target_link_libraries(${PROJECT_NAME}-processor PUBLIC rasm-emulation rasm-outcomes ${PROJECT_NAME}-abi)
