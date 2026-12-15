if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-events LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-events rhino_sdk_cpp::RhMaterialEditor Boost::scope)
