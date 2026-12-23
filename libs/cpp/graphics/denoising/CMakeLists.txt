set(architecture "${CMAKE_SYSTEM_PROCESSOR}")
if(CMAKE_OSX_ARCHITECTURES)
    set(architecture "${CMAKE_OSX_ARCHITECTURES}")
endif()
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Darwin" OR NOT architecture STREQUAL "arm64" OR NOT oidn IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-denoising VERSION 0.1.0 DESCRIPTION "OpenImageDenoise and MetalFX native bridge through a C23 interface" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

# --- [DISCOVERY]

find_package(OpenImageDenoise CONFIG REQUIRED GLOBAL)
include(GNUInstallDirs)

# --- [PATHS]

set(oidn_api OpenImageDenoise::OpenImageDenoise)
set(oidn_runtime ${oidn_api} ${oidn_api}_core ${oidn_api}_device_metal)
get_target_property(oidn_library ${oidn_api} LOCATION)
get_target_property(oidn_include ${oidn_api} INTERFACE_INCLUDE_DIRECTORIES)
cmake_path(GET oidn_include PARENT_PATH oidn_prefix)
cmake_path(GET oidn_include FILENAME oidn_includedir)
cmake_path(GET oidn_library PARENT_PATH oidn_libdir)
cmake_path(RELATIVE_PATH oidn_libdir BASE_DIRECTORY "${oidn_prefix}")
cmake_path(RELATIVE_PATH OpenImageDenoise_DIR BASE_DIRECTORY "${oidn_prefix}" OUTPUT_VARIABLE oidn_configdir)
cmake_path(GET oidn_configdir PARENT_PATH oidn_licensedir)
cmake_path(APPEND oidn_licensedir oidn)
cmake_path(ABSOLUTE_PATH oidn_libdir BASE_DIRECTORY "${CMAKE_INSTALL_PREFIX}" OUTPUT_VARIABLE oidn_rpath)
cmake_path(RELATIVE_PATH oidn_rpath BASE_DIRECTORY "${CMAKE_INSTALL_FULL_LIBDIR}")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED denoiser.mm metalfx.mm)
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES denoiser.h
    INTERFACE FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap Denoising.apinotes
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES errors.hpp
)
target_link_libraries(${PROJECT_NAME} PRIVATE ${oidn_api})
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal MetalFX)
set_target_properties(${PROJECT_NAME} PROPERTIES BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH @loader_path)
if(NOT oidn_rpath STREQUAL ".")
    set_property(TARGET ${PROJECT_NAME} APPEND PROPERTY INSTALL_RPATH "@loader_path/${oidn_rpath}")
endif()

list(TRANSFORM oidn_runtime REPLACE "^(.+)$" "$<TARGET_FILE:\\1>" OUTPUT_VARIABLE oidn_files)
add_custom_command(
    TARGET ${PROJECT_NAME}
    POST_BUILD
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${oidn_files} "$<TARGET_FILE_DIR:${PROJECT_NAME}>"
    VERBATIM
)

# --- [INSTALL] --------------------------------------------------------------------------

install(IMPORTED_RUNTIME_ARTIFACTS ${oidn_runtime} LIBRARY DESTINATION "${oidn_libdir}")
install(DIRECTORY "${OpenImageDenoise_DIR}/" DESTINATION "${oidn_configdir}")
install(DIRECTORY "${oidn_include}/OpenImageDenoise" DESTINATION "${oidn_includedir}")
install(FILES "${oidn_prefix}/${oidn_licensedir}/copyright" DESTINATION "${oidn_licensedir}")
