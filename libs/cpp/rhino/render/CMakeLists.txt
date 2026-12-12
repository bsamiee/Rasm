if(NOT TARGET rasm-rhino-core)
    return()
endif()

project(rasm-rhino-render LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-render OBJECT contents.mm windows.mm)
set_target_properties(rasm-rhino-render PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(rasm-rhino-render PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES state.hpp)
target_link_libraries(rasm-rhino-render PRIVATE rasm-rhino-core rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor)
