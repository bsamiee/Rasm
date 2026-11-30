# --- [HARDENING] ------------------------------------------------------------------------

set(CMAKE_CXX_FLAGS_INIT "-fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off -fzero-call-used-regs=used-gpr")
set(CMAKE_CXX_FLAGS_DEBUG_INIT "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG -ftrivial-auto-var-init=pattern")
foreach(config IN ITEMS RELEASE RELWITHDEBINFO MINSIZEREL)
    set(CMAKE_CXX_FLAGS_${config}_INIT "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE -D_FORTIFY_SOURCE=3 -ftrivial-auto-var-init=zero")
endforeach()
if(CMAKE_HOST_APPLE)
    foreach(kind IN ITEMS EXE SHARED MODULE)
        set(CMAKE_${kind}_LINKER_FLAGS_INIT "-Wl,-dead_strip")
    endforeach()
endif()

# --- [INSTRUMENTATION] ------------------------------------------------------------------

set(RASM_SANITIZERS "" CACHE STRING "Sanitizers every target compiles and links with")
if(RASM_SANITIZERS)
    list(JOIN RASM_SANITIZERS "," sanitizers)
    string(APPEND CMAKE_CXX_FLAGS_INIT " -fsanitize=${sanitizers} -fno-sanitize-recover=all -fno-omit-frame-pointer")
    foreach(config IN ITEMS RELEASE RELWITHDEBINFO MINSIZEREL)
        set(CMAKE_CXX_FLAGS_${config}_INIT "${CMAKE_CXX_FLAGS_DEBUG_INIT}")
    endforeach()
endif()
