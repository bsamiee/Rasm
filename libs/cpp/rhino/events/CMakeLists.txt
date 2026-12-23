if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-events LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-events PRIVATE rasm-rhino-render rhino_sdk_cpp::RhMaterialEditor Boost::scope)
