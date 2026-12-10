if(NOT TARGET rasm-handles)
    return()
endif()

project(rasm-rhino-core LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-abi INTERFACE)
target_sources(rasm-rhino-abi INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES handles.hpp status.hpp)
target_link_libraries(rasm-rhino-abi INTERFACE rasm-handles)

if(NOT APPLE OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES OR NOT unordered-dense IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

enable_language(C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(unordered_dense CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-core OBJECT main_thread.mm)
set_target_properties(rasm-rhino-core PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(
    rasm-rhino-core
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES boundary.hpp callbacks.hpp decoding.hpp interop.hpp main_thread.hpp slots.hpp
)
target_link_libraries(rasm-rhino-core PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum unordered_dense::unordered_dense)
