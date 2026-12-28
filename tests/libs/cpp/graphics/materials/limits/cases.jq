def case($stage; $claim; $law): "TEST_CASE(\"\($stage) \($claim)\", \"[limits]\") { limits::\($law)(\"\($stage)\"); }";

"#include <catch2/catch_test_macros.hpp>", "#include \"graphics/materials/limits/stages.hpp\"", "",
(.records[] | select(.role and .role != "field") | .name
    | case(.; "keeps every property in its range at each limit of its controls"; "expect_bounded_at_limits"),
      case(.; "refuses a value past a limit of its controls"; "expect_refused_past_limits"),
      case(.; "keeps every property in its range however far a field leads its controls"; "expect_bounded_behind_fields"),
      case(.; "shows each of its controls in some material the library ships"; "expect_controls_shown"))
