if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-viewport LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-viewport Boost::scope)
