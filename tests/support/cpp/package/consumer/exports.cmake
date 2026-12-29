cmake_minimum_required(VERSION 4.5)

# --- [INTERFACE] ------------------------------------------------------------------------

list(TRANSFORM sysroot PREPEND "-isysroot;")
set(language c-header)
if(library MATCHES "[.]dylib$")
    set(language objective-c-header)
endif()
execute_process(
    COMMAND "${compiler}" -extract-api -x ${language} ${standard} ${sysroot} -I "${include}" --product-name=interface ${headers} -o -
    OUTPUT_VARIABLE interface
    COMMAND_ERROR_IS_FATAL ANY
)
string(REGEX MATCHALL "\"c:@F@[^\"]+\"" declared "${interface}")
list(TRANSFORM declared REPLACE "^\"c:@F@(.+)\"$" "\\1")
list(REMOVE_DUPLICATES declared)

# --- [LIBRARY] --------------------------------------------------------------------------

set(table --dynamic)
set(prefix "")
if(library MATCHES "[.]dylib$")
    set(table --extern-only)
    set(prefix _)
endif()
execute_process(
    COMMAND "${nm}" ${table} --defined-only --format=just-symbols "${library}"
    OUTPUT_VARIABLE exported
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
)
string(REPLACE "\n" ";" exported "${exported}")
list(TRANSFORM exported REPLACE "^${prefix}" "")

# --- [COMPARISON] -----------------------------------------------------------------------

set(undeclared ${exported})
set(undefined ${declared})
list(REMOVE_ITEM undeclared ${declared})
list(REMOVE_ITEM undefined ${exported})
if(NOT exported OR undeclared OR undefined)
    list(JOIN undeclared "\n  " undeclared)
    list(JOIN undefined "\n  " undefined)
    message(FATAL_ERROR "${library} exports other functions than its installed headers declare\nexported alone:\n  ${undeclared}\ndeclared alone:\n  ${undefined}")
endif()
