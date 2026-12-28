project(rasm-rhino-input LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-input PUBLIC rasm-rhino-widgets PRIVATE Boost::scope)
target_frameworks(rasm-rhino-input PRIVATE AppKit)
