# --- [INPUTS] ---------------------------------------------------------------------------

def pairs: split("\n") | map(select(. != "") | split(" ") | {key: .[0], value: (.[1:] | join(" "))});

(.records | map(.presets |= reduce .[]? as $look ([]; if any(.[]; .name == $look.name) then map(if .name == $look.name then $look else . end) else . + [$look] end)) | INDEX(.name)) as $records
| ($types | pairs | from_entries) as $types
| ($headers | pairs | map({key: .value, value: .key}) | from_entries) as $spaces
| ($homes | split("\n") | map(capture("^(?<path>.*):\\} (?<key>\\w+);$") | {key, value: $spaces[.path]}) | from_entries) as $spaces

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NAMES]

| def pascal: reduce (gsub("\\W+"; "_") | split("_")[] | select(. != "") | (.[:1] | ascii_upcase) + .[1:]) as $word (""; if test("\\d$") and ($word | test("^\\d")) then "\(.)_\($word)" else . + $word end);

def spoken: gsub("_"; " ") | (.[:1] | ascii_upcase) + .[1:];

def plain: sub("^(imaging|effect|shading|metal)_"; ""; "i") | sub("_parameters$"; "");

def bare: plain as $name | ($name | sub("_code$"; "") | pascal) as $short | if ($name | endswith("_code")) and any($records[]; .name | plain | pascal == $short) then $name | pascal else $short end;

def typed: $types[.] // "\($spaces[.] // error("\(.) stands in a header no RecordHeader row names")).\(bare)";

def escaped: if IN("as", "base", "checked", "event", "fixed", "in", "is", "lock", "new", "object", "operator", "out", "params", "ref", "string") then "@\(.)" else . end;

# --- [UNITS]

def integers: {uint32: "uint", int32: "int", uint16: "ushort", uint8: "byte"};

def quantities: def held($type; $unit): {type: "UnitsNet.\($type)", from: "UnitsNet.\($type).From\($unit)", to: $unit, power: "", factor: ""};
    {
        "m": held("Length"; "Meters"), "um": (held("Length"; "Micrometers") | .power = "e-6"), "m-1": held("ReciprocalLength"; "InverseMeters"), "m-2": held("ReciprocalArea"; "InverseSquareMeters"),
        "rad": held("Angle"; "Radians"), "rad.s-1": held("RotationalSpeed"; "RadiansPerSecond"), "Hz": held("Frequency"; "Hertz"), "s-1": held("Frequency"; "PerSecond"),
        "m.s-1": held("Speed"; "MetersPerSecond"), "mm.h-1": (held("Speed"; "MillimetersPerHour") | .factor = " / 3.6e6d"), "m.s-2": held("Acceleration"; "MetersPerSecondSquared"),
        "m2.s-1": held("KinematicViscosity"; "SquareMetersPerSecond"), "Pa.s": held("DynamicViscosity"; "PascalSeconds"), "Pa": held("Pressure"; "Pascals"),
        "kg.m-1": held("LinearDensity"; "KilogramsPerMeter"), "kg.m-2": held("AreaDensity"; "KilogramsPerSquareMeter"), "kg.m-3": held("Density"; "KilogramsPerCubicMeter"),
        "N.m-1": held("ForcePerLength"; "NewtonsPerMeter"), "N.m-3": held("SpecificWeight"; "NewtonsPerCubicMeter"),
        "K": held("Temperature"; "Kelvins"), "K{difference}": held("TemperatureDelta"; "Kelvins"), "K-1": held("CoefficientOfThermalExpansion"; "PerKelvin"),
        "J": held("Energy"; "Joules"), "J.kg-1": held("SpecificEnergy"; "JoulesPerKilogram"), "J.kg-1.K-1": held("SpecificEntropy"; "JoulesPerKilogramKelvin"),
        "W.m-2": held("Irradiance"; "WattsPerSquareMeter"), "W.m-3": held("PowerDensity"; "WattsPerCubicMeter"), "cd.m-2": held("Luminance"; "CandelasPerSquareMeter"),
        "s": {type: "NodaTime.Duration", from: "NodaTime.Duration.FromSeconds", to: "TotalSeconds", power: "", factor: ""}
    };

def quantity: (.code // "1") as $code | if $code == "1" or ($code | startswith("{")) then null else quantities[$code] // error("\(.path) is in \($code), which no quantity holds") end;

# --- [SHAPES]

def seeded: .part == "metal_seed_parameters";

def gamut: .type == "metal_working_gamut";

def given: .supplied or (.kind | IN("picture", "guide", "response", "field"));

def shape: quantity as $quantity | (.part // .enumeration) as $stated
    | if seeded then {type: "int", form: "seed"}
      elif $stated != null then {type: ($stated | typed), form: (if $types[$stated] != null then "stated" else .kind end)}
      elif .kind == "color" then {type: "Wacton.Unicolour.Unicolour", form: "color"}
      elif .scalar == "float32" and .lanes > 1 and .lane_names == null and $quantity == null then {type: "System.Numerics.Vector\(.lanes)", form: "vector"}
      elif $quantity != null then {type: $quantity.type, form: "quantity", $quantity}
      elif .code == "{short_side}" and .least >= 0 then {type: "Rasm.Imaging.Pixels.ShortSideLength", form: "share"}
      elif .scalar == "float32" then {type: "float", form: "float"}
      elif .least == 0 and .most == 1 then {type: "bool", form: "truth"}
      else {type: (if .scalar == "uint32" and (.most // 4294967295) > 2147483647 then "uint" else "int" end), form: "whole"} end;

def lanes: .lane_names // ["x", "y", "z", "w"][:.lanes];

def properties: . as $record | .parameters[] | select((given or .counts != null) | not) | (if .when != null then error("\($record.name).\(.path) shares its memory with other members, which no property states") else . end) | . as $member | shape as $shape | (.path | pascal) as $name
    | {$name, $member, $shape, lane: 0, type: $shape.type, title: (if .title == (.path | spoken) then null else .title end)}
    | if $member.kind == "rows" then .type = "Seq<\($shape.type)>" elif $member.count != null then .type = "Seq<\($shape.type)>" | .counter = (first($record.parameters[] | select(.counts == $member.path) | .path) // null) else . end
    | if ($member.lanes // 1) == 1 or ($shape.form | IN("color", "vector")) then .
      elif $member.count != null then error("\($record.name).\($member.path) lists vectors of \($shape.type), which no property states")
      else ($member | lanes | to_entries[]) as $lane | .name = $name + ($lane.value | pascal) | .lane = $lane.key | .title = null end;

# --- [VALUES]

def figure($suffix): "\(. + 0 | tojson)\($suffix)";

def bound($quantity): if . == null then null elif $quantity == null then figure("d")
    else (. + 0 | tojson) as $text | if $quantity.power != "" and ($text | test("[eE]")) then "\($text)d * 1\($quantity.power)d" else "\($text)\($quantity.power)d\($quantity.factor)" end end;

def literal($values; $at): .member as $member | .shape as $shape
    | [range($member.lanes // 1) as $lane | $values[$at][$lane]? // 0 | if . < ($member.least // .) then $member.least elif . > ($member.most // .) then $member.most else . end] as $lanes
    | $lanes[.lane] as $value
    | if $shape.form == "seed" then $values["\($at).seed"][0]? // 0 | tojson
      elif $shape.form == "color" then "new(Rasm.Imaging.Color.Gamut.StandardRgb.Configuration, Wacton.Unicolour.ColourSpace.RgbLinear, \($lanes | map(figure("d")) | join(", ")))"
      elif $shape.form == "vector" then "new(\($lanes | map(figure("f")) | join(", ")))"
      elif $shape.form == "quantity" then "\($shape.quantity.from)(\($value | figure("d")))"
      elif $shape.form == "float" then $value | figure("f")
      elif $shape.form == "share" then "\($shape.type).Create(\($value | figure("f")))"
      elif $shape.form == "truth" then "\($value == 1)"
      elif $shape.form == "whole" then $value | figure(if $shape.type == "uint" then "u" else "" end)
      elif $shape.form == "choice" then first($member.cases[] | select(.value == $value) | "\($shape.type).\(.name | pascal)") // "(\($shape.type))\($value)"
      else error("\($at) takes \($shape.type), whose values no document states") end;

def texts($look; $prefix): def changed($look; $prefix): . as $record | ([texts(.presets[0] // {values: {}}; "")] | map({key: .name, value: .text}) | from_entries) as $first
        | [$record | texts($look; $prefix) | select(.text != $first[.name]) | "\(.name) = \(.text)"];
    def part($look; $prefix; $place): .shape.type as $type | $records[.member.part] as $part | ($part | changed($look; $prefix)) as $changes
        | (($look.bases // {})[$place] | strings | ltrimstr("\($part.name)_") | . as $name | first($part.presets[]? | select(.name == $name))) // null
        | if $changes == [] then "new()" elif . != null and (. as $base | $part | changed($base; "")) == $changes then "\($type).\(.name | pascal)" else "new() { \($changes | join(", ")) }" end;
    def one($at): if .shape.form == "part" then part($look; "\($at)."; $at) else literal($look.values; $at) end;
    properties | select(.shape.form != "stated") | . as $property | "\($prefix)\(.member.path)" as $at | {name, text: (if .shape.form == "rows" then "[\([$look.rows[$at]?[]? as $entry | $property | part($entry; ""; "")] | join(", "))]"
        elif .member.count == null then one($at)
        else (if .counter != null then $look.values["\($prefix)\(.counter)"][0]? // 0 else [$look.values | keys[] | select(startswith("\($at)[")) | ltrimstr("\($at)[") | split("]")[0] | tonumber + 1] | max // 0 end) as $count
            | "[\([range($count) as $index | $property | one("\($at)[\($index)]")] | join(", "))]" end)};

# --- [RECORDS]

def attributes: map(strings) | if . == [] then "" else "[\(join(", "))] " end;

def described: if (.meaning // "") == "" then null else "Description(\(.meaning | tojson))" end;

def limits: .member as $member | .shape as $shape
    | if $shape.type == "uint" or ($shape.form | IN("quantity", "float", "share", "vector", "whole") | not) or ($member.least == null and $member.most == null) or ($member.least == -2147483648 and $member.most == 2147483647) then empty
      else "Range(\($member.least | bound($shape.quantity) // "double.NegativeInfinity"), \($member.most | bound($shape.quantity) // "double.PositiveInfinity"))",
          (if $member.usual_least == null then empty else "Usual(\($member.usual_least | bound($shape.quantity)), \($member.usual_most | bound($shape.quantity)))" end) end;

def record: . as $record | (.name | bare) as $name | [properties] as $properties | [.presets // [] | .[].name | pascal] as $looks
    | ([texts(.presets[0] // {values: {}}; "")] | map({key: .name, value: .text}) | from_entries) as $first
    | ([$properties[].name, "Default", "Presets"] | . - (. - $looks)) as $shared
    | if $shared != [] then error("\(.name) gives a look and a control the name \($shared | join(", "))") else . end
    | (described | select(. != null) | "[\(.)]"),
      "public sealed partial record \($name) {",
      "    public static \($name) Default { get; } = new();",
      (.presets[]? as $look | $record | [texts($look; "") | select(.text != $first[.name]) | "\(.name) = \(.text)"]
          | "    public static \($name) \($look.name | pascal) { get; } = \(if . == [] then "Default" else "new() { \(join(", ")) }" end);"),
      (if $looks == [] then empty else "    public static Seq<Preset<\($name)>> Presets { get; } = [",
          (.presets[] | "        new(\(.name | tojson), \(.title | tojson), \(.name | pascal))"
              + ([(select(.family != null) | "Family = \(.family | tojson)"), (select(.source != null) | "Source = \(.source | tojson)"), (select(.synonyms != null) | "Synonyms = [\(.synonyms | map(tojson) | join(", "))]")] | if . == [] then "" else " { \(join(", ")) }" end) + ","),
          "    ];" end),
      "",
      ($properties[] | "    \([(.member | described), (.title | strings | "Display(Name = \(tojson))"), limits, (.member.count | numbers | "MaxLength(\(.))")] | attributes)public \(.type) \(.name) { get; init; } = \(
          if .shape.form == "stated" then "\(.type).Default" else $first[.name] end);"),
      "}", "";

def enumeration: (if .flags then "[Flags]" else empty end),
    "public enum \(.enumeration | bare) : \(integers[.scalar]) {",
    (.cases[] | "    \([described, (if .title == (.name | spoken) then null else "Display(Name = \(.title | tojson))" end)] | attributes)\(.name | pascal) = \(.value),"),
    "}", "";

# --- [FILLING]

def native: if .type | test("^(packed|simd)_") then "System.Numerics.Vector\(.lanes)" elif .scalar != null and .kind != "choice" then ({float32: "float"} + integers)[.scalar] else .type end;

def arguments: [.parameters[] | if gamut or .kind == "color" then {name: "working", type: "Rasm.Imaging.Color.Gamut"}
    elif given or seeded then {name: .path, type: native}
    elif .kind == "rows" then {name: "pins", type: "PinnedMemory"}, (.path as $path | $records[.part] | arguments[] | if IN(.name; "working", "pins") then . else error("\($path) lists records of which a draw supplies \(.name)") end)
    elif .kind == "part" and $types[.part] == null then .path as $path | $records[.part] | arguments[] | if IN(.name; "working", "pins") then . else .name = "\($path)_\(.name)" end
    else empty end] | reduce .[] as $argument ([]; if any(.[]; .name == $argument.name) then . else . + [$argument] end);

def filled: . as $member | .path as $path | (.path | pascal) as $name
    | if gamut then "working.Parameters()" elif given or seeded then $path | escaped
      elif .counts != null then "(\(integers[.scalar]))source.\(.counts | pascal).Count"
      else shape as $shape | integers[.scalar // ""] as $scalar
          | def read($value): if $shape.form == "quantity" then "(float)\($value).\($shape.quantity.to)"
                elif $shape.form == "color" then "working.Linear(\($value)).AsVector3()"
                elif $shape.form == "stated" then "\($value).\(if $member.kind == "choice" then "Code" else "Parameters" end)()"
                elif $shape.form | IN("part", "rows") then "\($value).Parameters(\([$records[$member.part] | arguments[] | if IN(.name; "working", "pins") then .name else "\($path)_\(.name)" end] | join(", ")))"
                elif $shape.form == "choice" then "(\($member.enumeration))\($value)"
                elif $shape.form == "share" then "(float)\($value)"
                elif $shape.form == "truth" then "\($value) ? (\($scalar))1 : (\($scalar))0"
                elif $shape.form == "whole" and $shape.type != $scalar then "(\($scalar))\($value)"
                else $value end;
            if $shape.form == "rows" then "new() { first = pins.Of<\(.part)>(source.\($name).Map(held => \(read("held"))).ToArray()), count = (uint)source.\($name).Count }"
            elif .count != null then read("held") as $read | if $read == "held" then "source.\($name).ToArray()" else "source.\($name).Map(held => \($read)).ToArray()" end
            elif (.lanes // 1) > 1 and ($shape.form | IN("color", "vector") | not) then "new(\([lanes[] | read("source.\($name)\(pascal)")] | join(", ")))"
            else read("source.\($name)") end end;

def filling: "    internal static \(.name) Parameters(\(["this \(.name | typed) source", (arguments[] | "\(.type) \(.name | escaped)")] | join(", ")))",
    "        => new() {",
    (.parameters[] | "            \(.path | escaped) = \(filled),"),
    "        };";

# --- [OUTPUT] ---------------------------------------------------------------------------

(def authored($name): if has($name) then . else .[$name] = true | reduce ($records[$name].parameters[] | select(given or seeded | not) | .part // empty) as $part (.; authored($part)) end;
    reduce ($records[] | select((.presets // []) != []) | .name) as $name ({}; authored($name))) as $authored
| [$records[] | select($authored[.name] and $spaces[.name] == $space and $types[.name] == null)] as $listed
| if $form == "Records" then
    "using System.ComponentModel;", "using System.ComponentModel.DataAnnotations;", "using Rasm.Editing.Properties;", "using Rasm.Imaging;", "", "namespace \($space);", "",
    ([$listed[].parameters[] | select(.enumeration != null and (given | not) and $types[.enumeration] == null and $spaces[.enumeration] == $space)] | unique_by(.enumeration)[] | enumeration),
    ($listed[] | record)
  else
    "using System.Numerics;", "using Rasm.ClangSharp;", ($usings | split(";")[] | "using \(.);"), "", "namespace \($namespace);", "", "internal static unsafe class \($space | split(".") | last)Parameters {", ($listed[] | filling), "}"
  end
