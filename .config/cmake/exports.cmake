execute_process(
    COMMAND "${nm}" --extern-only --defined-only --format=just-symbols ${objects}
    OUTPUT_VARIABLE symbols
    COMMAND_ERROR_IS_FATAL ANY
)
string(REGEX MATCHALL "\n(${prefixes})[A-Za-z0-9_]+" names "\n${symbols}")
list(REMOVE_DUPLICATES names)
list(JOIN names "" names)
file(CONFIGURE OUTPUT "${exports}" CONTENT "EXPORTS${names}\n" @ONLY)
