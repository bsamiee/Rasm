if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-render LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-render rhino_sdk_cpp::RhMaterialEditor Boost::scope)
