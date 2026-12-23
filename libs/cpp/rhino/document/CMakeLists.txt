if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-document LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-document PRIVATE rasm-rhino-events Boost::scope)
target_frameworks(rasm-rhino-document PUBLIC CoreFoundation CoreGraphics CoreText Foundation)
