include "walk";

def number: if . == null then error("a limit is missing") else tostring end;

def units: [inputs | input_filename as $unit | capture("^MATERIAL_(?:FIELD_STAGE|STAGE|JOIN|LOSS)\\((?<name>\\w+)\\)") + {unit: $unit}];

def cases: "#include <catch2/catch_test_macros.hpp>", "#include \"limits.hpp\"", "",
    (units[].name
    | "TEST_CASE(\"\(.) keeps every property in its range at each limit of its controls\", \"[limits]\") { limits::expect_bounded_at_limits(\"\(.)\"); }",
      "TEST_CASE(\"\(.) returns whatever its record holds\", \"[limits]\") { limits::expect_return_past_limits(\"\(.)\"); }");

def bounded: if .kind == "choice" then . + (.cases | map(.value) | {least: min, most: max}) elif .share then .most = 1 else . end;

def rows($listing): units as $stages | ($listing.records | INDEX(.name)) as $records
    | [$stages[].name | $records[.] | .controls = [walk($records; .name; ""; 0) | select((.kind | IN("number", "color", "choice", "entry", "surface", "word")) and (.supplied | not)) | bounded] | .presets //= []] as $held
    | ($stages | map(.unit) | unique[] | "#include \(tojson)"), "namespace limits {",
    ($held[] | .name as $stage
        | "static constexpr std::array<Control, \(.controls | length)> \($stage)_controls{{", (.controls[] | "    {\(.path | tojson), __builtin_offsetof(\($stage), \(.path)), Scalar::\(.scalar), \(.lanes)U, \(.least | number), \(.most | number)},"), "}};",
        (.controls as $controls | .presets | to_entries[] | .key as $index | .value.values as $values
            | "static constexpr std::array \($stage)_\($index)_values{\([$controls[] | ($values[.path] // [range(.lanes) | 0])[] | if . == null then "__builtin_inf()" else "double(\(.))" end] | join(", "))};"),
        "static constexpr std::array<Preset, \(.presets | length)> \($stage)_presets{{", (.presets | to_entries[] | "    {\(.value.name | tojson), \($stage)_\(.key)_values},"), "}};"),
    "static constexpr std::array listed_properties{", ($listing.channels[] | select(.derived | not) | "    Property{\(.name | tojson), \(.property)U, \(.lanes)U, \(.least | number), \(.most | number)},"), "};",
    "static constexpr std::array listed_subjects{", ($held[] | "    Subject{\(.name | tojson), sizeof(\(.name)), \(.name)_controls, \(.name)_presets, form<\(.name)>},"), "};",
    "}";
