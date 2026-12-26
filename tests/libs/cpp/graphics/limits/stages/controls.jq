def number: if . == null then error("a limit is missing") else tostring end;
def reach: if .least != null and .most != null then [.least, .most]
    elif .cases != [] then [([.cases[].value] | min), ([.cases[].value] | max)]
    else {uint32: [0, 4294967295], int32: [-2147483648, 2147483647], uint16: [0, 65535], uint8: [0, 255], float32: [0, 1]}[.scalar] end;
if $cases then "#include <catch2/catch_test_macros.hpp>", "", "#include \"limits.hpp\"", "", (.stages[].name
    | "TEST_CASE(\"\(.) keeps every property in its range at each limit of its controls\", \"[limits]\") { limits::expect_bounded_at_limits(limits::subject(\"\(.)\")); }",
      "TEST_CASE(\"\(.) returns whatever its record holds\", \"[limits]\") { limits::expect_return_past_limits(limits::subject(\"\(.)\")); }")
else "namespace limits {",
    (.stages[] | .name as $stage
        | "static constexpr std::array<Control, \(.parameters | length)> \($stage)_controls{{", (.parameters[] | reach as [$least, $most] | "    {\(.path | tojson), __builtin_offsetof(\($stage), \(.path)), Scalar::\(.scalar), \(.lanes)U, \($least | number), \($most | number)},"), "}};",
        (.parameters as $controls | .presets | to_entries[] | .key as $index | .value.values as $values
            | "static constexpr std::array \($stage)_\($index)_values{\([$controls[] | ($values[.path] // [range(.lanes) | 0])[] | if . == null then "__builtin_inf()" else "double(\(.))" end] | join(", "))};"),
        "static constexpr std::array<Preset, \(.presets | length)> \($stage)_presets{{", (.presets | to_entries[] | "    {\(.value.name | tojson), \($stage)_\(.key)_values},"), "}};"),
    "static constexpr std::array listed_properties{", (.channels[] | select(.derived | not) | "    Property{\(.name | tojson), \(.property)U, \(.lanes)U, \(.least | number), \(.most | number)},"), "};",
    "static constexpr std::array listed_subjects{", (.stages[] | "    Subject{\(.name | tojson), sizeof(\(.name)), \(.name)_controls, \(.name)_presets, form<\(.name)>},"), "};",
    "}"
end
