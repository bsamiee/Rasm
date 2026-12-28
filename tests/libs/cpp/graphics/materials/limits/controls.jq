def number: if . == null then error("a limit is missing") else tostring end;

def units: [inputs | input_filename as $unit | capture("^MATERIAL_(?:FIELD_STAGE|STAGE|JOIN|WEAR|BREAK)\\((?<name>\\w+)\\)") + {unit: $unit}];

def cases: "#include <catch2/catch_test_macros.hpp>", "#include \"limits.hpp\"", "",
    (units[].name
    | "TEST_CASE(\"\(.) keeps every property in its range at each limit of its controls\", \"[limits]\") { limits::expect_bounded_at_limits(\"\(.)\"); }",
      "TEST_CASE(\"\(.) returns whatever its record holds\", \"[limits]\") { limits::expect_return_past_limits(\"\(.)\"); }");

def rows($listing): units as $stages | $listing | INDEX(.stages[]; .name) as $all | .stages = [$stages[].name | $all[.]]
    | ($stages | map(.unit) | unique[] | "#include \(tojson)"), "namespace limits {",
    (.stages[] | .name as $stage
        | "static constexpr std::array<Control, \(.parameters | length)> \($stage)_controls{{", (.parameters[] | "    {\(.path | tojson), __builtin_offsetof(\($stage), \(.path)), Scalar::\(.scalar), \(.lanes)U, \(.least | number), \(.most | number)},"), "}};",
        (.parameters as $controls | .presets | to_entries[] | .key as $index | .value.values as $values
            | "static constexpr std::array \($stage)_\($index)_values{\([$controls[] | ($values[.path] // [range(.lanes) | 0])[] | if . == null then "__builtin_inf()" else "double(\(.))" end] | join(", "))};"),
        "static constexpr std::array<Preset, \(.presets | length)> \($stage)_presets{{", (.presets | to_entries[] | "    {\(.value.name | tojson), \($stage)_\(.key)_values},"), "}};"),
    "static constexpr std::array listed_properties{", (.channels[] | select(.derived | not) | "    Property{\(.name | tojson), \(.property)U, \(.lanes)U, \(.least | number), \(.most | number)},"), "};",
    "static constexpr std::array listed_subjects{", (.stages[] | "    Subject{\(.name | tojson), sizeof(\(.name)), \(.name)_controls, \(.name)_presets, form<\(.name)>},"), "};",
    "}";
