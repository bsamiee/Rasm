# --- [OPERATIONS] -----------------------------------------------------------------------

def stages($chains): .. | objects | (.stage? | strings), (.chain? | strings | $chains[.] | stages($chains));

def case($stage; $claim; $law; $more): "TEST_CASE(\"\($stage) \($claim)\", \"[limits]\") { limits::\($law)(\"\($stage)\"\($more)); }";

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

. as $book | .chains as $chains
| [$chains | to_entries[] | .key as $name | .value | stages($chains) | {stage: ., chain: $name}] | group_by(.stage) | map({key: .[0].stage, value: (map(.chain) | unique | map(tojson) | join(", "))}) | from_entries as $by_stage
| "#include <catch2/catch_test_macros.hpp>", "#include \"graphics/materials/limits/stages.hxx\"", "",
($book.records[] | select(.role and .role != "field") | .name
    | case(.; "keeps every property in its range at each limit of its controls"; "expect_bounded_at_limits"; ""),
      case(.; "refuses a value past a limit of its controls"; "expect_refused_past_limits"; ""),
      case(.; "keeps every property in its range however far a field leads its controls"; "expect_bounded_behind_fields"; ""),
      case(.; "shows each of its controls in some material the library ships"; "expect_controls_shown"; ", {\($by_stage[.] // "")}"))
