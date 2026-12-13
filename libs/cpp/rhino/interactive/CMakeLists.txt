if(NOT TARGET rasm-rhino-viewport)
    return()
endif()

project(rasm-rhino-interactive LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-interactive rasm-rhino-viewport Boost::scope)
