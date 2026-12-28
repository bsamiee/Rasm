# --- [INPUTS] ---------------------------------------------------------------------------

def pairs: split("\n") | map(select(. != "") | split(" ") | {key: .[0], value: (.[1:] | join(" "))});

(.records | INDEX(.name)) as $records
| (.enumerations | INDEX(.name)) as $enumerations
| ($types | split("\n") | map(select(. != "") | split(" "))) as $named
| ($named | map(select(.[2] != "name") | {key: .[0], value: .[1]}) | from_entries) as $types
| ($named | map(select(.[3] == "true") | {key: .[0], value: true}) | from_entries) as $fallible
| ($named | map(select(.[2] == "name") | {key: .[0], value: (.[1] | split(".") | last)}) | from_entries) as $renamed
| ($headers | pairs | map({key: .value, value: .key}) | from_entries) as $spaces
| ($homes | split("\n") | map(capture("^(?<path>.*):\\} (?<key>\\w+);$") | {key, value: $spaces[.path]}) | from_entries) as $spaces

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NAMES]

| def pascal: reduce (gsub("\\W+"; "_") | split("_")[] | select(. != "") | (.[:1] | ascii_upcase) + .[1:]) as $word (""; if test("\\d$") and ($word | test("^\\d")) then "\(.)_\($word)" else . + $word end);

def spoken: gsub("_"; " ") | (.[:1] | ascii_upcase) + .[1:];

def plain: sub("^(imaging|effect|shading|metal|simulation)_"; ""; "i") | sub("_parameters$"; "");

def bare: $renamed[.] // (plain as $name | ($name | sub("_code$"; "") | pascal) as $short | if ($name | endswith("_code")) and any($records[]; .name | plain | pascal == $short) then $name | pascal else $short end);

def typed: $types[.] // "\($spaces[.] // error("\(.) stands in a header no RecordHeader row names")).\(bare)";

def bound: . as $name | if $types[$name] // "" | endswith(".\($name)") then $types[$name] elif $spaces[$name] | IN($namespace, ($references | split(";")[-1])) then "\($spaces[$name]).\($name)" else "Rasm.Imaging.Shading.\($name)" end;

def escaped: if IN("as", "base", "checked", "event", "fixed", "in", "interface", "is", "lock", "new", "object", "operator", "out", "params", "ref", "string") then "@\(.)" else . end;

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
        "W.m-2": held("Irradiance"; "WattsPerSquareMeter"), "W.m-3": held("PowerDensity"; "WattsPerCubicMeter"), "cd.m-2": held("Luminance"; "CandelasPerSquareMeter"), "lx": held("Illuminance"; "Lux"),
        "s": {type: "NodaTime.Duration", from: "NodaTime.Duration.FromSeconds", to: "TotalSeconds", power: "", factor: ""}
    };

def plain_units: {"J.m-2": "J/m²", "kg.m-4": "kg/m⁴", "kg.m-3.s-1": "kg/(m³·s)", "m2.kg-1": "m²/kg", "mg.m-2.d-1": "mg/(m²·d)", "W.m-2.sr-1": "W/(m²·sr)", "W.m-3.sr-1": "W/(m³·sr)"};

def stored_units: {"a": "UnitsNet.Units.DurationUnit.JulianYear"};

def quantity: (.code // "1") as $code | if $code == "1" or ($code | startswith("{")) or plain_units[$code] != null or stored_units[$code] != null then null else quantities[$code] // error("\(.path) is in \($code), which no quantity holds") end;

# --- [SHAPES]

def seeded: .part == "shading_random_seed";

def gamut: .type == "shading_color_gamut";

def given: .supplied or gamut or (.kind | IN("picture", "guide", "response", "field"));

def shape: quantity as $quantity | (.part // .enumeration) as $stated
    | if seeded then {type: "int", form: "seed"}
      elif $stated != null then {type: ($stated | typed), form: (if .kind == "part" and $types[$stated] != null then "stated" else .kind end)}
      elif .kind == "color" then {type: "Wacton.Unicolour.Unicolour", form: "color"}
      elif .scalar == "float32" and .lanes > 1 and .lane_names == null and ($quantity == null or .count != null) then {type: "System.Numerics.Vector\(.lanes)", form: "vector"}
      elif $quantity != null then {type: $quantity.type, form: "quantity", $quantity}
      elif .code == "{short_side}" and .least >= 0 then {type: "Rasm.Imaging.Pixels.ShortSideLength", form: "share"}
      elif .scalar == "float32" then {type: "float", form: "float"}
      elif .scalar == "float16" then {type: "float", form: "half"}
      elif .least == 0 and .most == 1 then {type: "bool", form: "truth"}
      else {type: (if .scalar == "uint32" and (.most // 4294967295) > 2147483647 then "uint" else "int" end), form: "whole"} end;

def optional: .kind == "rows" and .pointer == true and .count == 1;

def choices: [.parameters[].when.path // empty] | unique;

def follows($record): $form == "Followed" and ($record.name | IN($fixed | split(";")[]) | not) and .member.count == null and (.member.kind | IN("number", "color")) and (.shape.form | IN("color", "float", "quantity", "share", "vector"));

def cased($record): .path as $path | [.cases[].name as $case | $record.parameters[] | select(.when.path == $path and .when.case == $case)];

def bodiless($record): .path as $path | [.cases[].name] - [cased($record)[].when.case]
    | if length > 1 then error("\($record.name).\($path) gives \(join(" and ")) no member, and an absent choice states one alone") else .[0] end;

def lanes: .lane_names // ["x", "y", "z", "w"][:.lanes];

def properties: . as $record | choices as $choices | .parameters[] | select((given or .counts != null or .when != null) | not) | . as $member
    | (if IN(.path; $choices[]) then {type: (.enumeration | typed), form: "union", cases: cased($record), bodiless: bodiless($record)} else shape end) as $shape | (.path | pascal) as $name
    | {$name, $member, $shape, lane: 0, upright: IN("\($record.name).\($member.path)"; $upright | split(";")[]), type: $shape.type, title: (if .title == (.path | spoken) then null else .title end)}
    | if ($member | optional) or $shape.bodiless != null then .type = "Option<\($shape.type)>" elif $member.kind == "rows" then .type = "Seq<\($shape.type)>" elif $member.count != null then .type = "Seq<\($shape.type)>" | .counter = (first($record.parameters[] | select(.counts == $member.path) | .path) // null) else . end
    | if ($member.lanes // 1) == 1 or ($shape.form | IN("color", "vector")) then .
      elif $member.count != null then error("\($record.name).\($member.path) lists vectors of \($shape.type), which no property states")
      else ($member | lanes | to_entries[]) as $lane | .name = $name + ($lane.value | pascal) | .lane = $lane.key | .title = null end
    | if follows($record) then .follows = true | .type = "Followed<\(.type)>" else . end;

def look($record): .name | pascal | if test("^\\d") then ($record | bare | [scan("[A-Z][^A-Z]*")][-1]) + . else . end
    | . as $look | if IN("Default", "Presets") or ($types[$record] == null and any($records[$record] | properties; .name == $look)) then . + "Look" else . end;

# --- [VALUES]

def figure($suffix): if . == null or . == infinite then {d: "double.PositiveInfinity", f: "float.PositiveInfinity"}[$suffix] else "\(. + 0 | tojson)\($suffix)" end;

def bound($quantity): if . == null then null elif $quantity == null then figure("d")
    else (. + 0 | tojson) as $text | if $quantity.power != "" and ($text | test("[eE]")) then "\($text)d * 1\($quantity.power)d" else "\($text)\($quantity.power)d\($quantity.factor)" end end;

def literal($values; $at): .member as $member | .shape as $shape
    | ($values[$at] | arrays // []) as $given | (if .upright and $given != [] then [$given[0], 0 - $given[2], $given[1]] else $given end) as $stated | [range($member.lanes // 1) as $lane | if $lane < ($stated | length) then $stated[$lane] // infinite else 0 end | if . < ($member.least // .) then $member.least elif . > ($member.most // .) then $member.most else . end] as $lanes
    | $lanes[.lane] as $value | (if .follows then " \($shape.type)" else "" end) as $named
    | if $shape.form == "seed" then $values["\($at).seed"][0]? // 0 | tojson
      elif $shape.form == "color" then "new\($named)(Rasm.Imaging.Color.Gamut.StandardRgb.Configuration, Wacton.Unicolour.ColourSpace.RgbLinear, \($lanes | map(figure("d")) | join(", ")))"
      elif $shape.form == "vector" then "new\($named)(\($lanes | map(figure("f")) | join(", ")))"
      elif $shape.type == "NodaTime.Duration" and $value == infinite then "NodaTime.Duration.MaxValue"
      elif $shape.form == "quantity" then "\($shape.quantity.from)(\($value | figure("d")))"
      elif $shape.form | IN("float", "half") then $value | figure("f")
      elif $shape.form == "share" then "\($shape.type).Create(\($value | figure("f")))"
      elif $shape.form == "truth" then "\($value == 1)"
      elif $shape.form == "whole" then $value | figure(if $shape.type == "uint" then "u" else "" end)
      elif $shape.form == "choice" then first($member.cases[] | select(.value == $value) | "\($shape.type).\(.name | pascal)") // "(\($shape.type))\($value)"
      else error("\($at) takes \($shape.type), whose values no document states") end;

def native($look; $prefix): "new() { \([.parameters[] | . as $member | "\($prefix)\(.path)" as $at
    | (if .kind == "part" then select(any($look.values | keys[]; startswith("\($at)."))) | $records[.part] | native($look; "\($at).")
       else $look.values[$at] // empty | arrays | if $member.kind == "choice" then "(\($types[$member.enumeration] // ($member.enumeration | if $form == "Parameters" then . else bound end)))\(.[0])"
           else map(figure({float32: "f", uint32: "u"}[$member.scalar] // "")) | if length == 1 then .[0] else "new(\(join(", ")))" end end end)
    | "\($member.path | escaped) = \(.)"] | join(", ")) }";

def unrolled($record): def lists($prefix): .parameters[] | "\($prefix)\(.path)" as $at | if .count != null then {$at, lanes: (.lanes // 1)} elif .kind == "part" then $records[.part] // empty | lists("\($at).") else empty end;
    .values as $values | reduce ($record | lists("") | select(($values[.at] | type) == "array")) as {$at, $lanes} (.;
        .values += ([range(($values[$at] | length) / $lanes) as $index | {"\($at)[\($index)]": $values[$at][$index * $lanes:][:$lanes]}] | add // {}));

def texts($firsts; $look; $prefix): def changed($look; $prefix): $firsts[.name] as $first
        | [texts($firsts; $look; $prefix) | select(.text != $first[.name]) | "\(.name) = \(.text)"];
    def part($look; $prefix; $place): .shape.type as $type | $records[.member.part] as $part | ($part | changed($look; $prefix)) as $changes
        | (($look.bases // {})[$place] | strings | . as $name | first($part.presets[]? | select(.name == $name))) // null
        | if $changes == [] then "new()" elif . != null and (. as $base | $part | changed($base; "")) == $changes then "\($type).\(look($part.name))" else "new() { \($changes | join(", ")) }" end;
    def chosen: .shape as $union | "\($prefix)\(.member.path)" as $at | ($look.values[$at][0]? // 0) as $value | first(.member.cases[] | select(.value == $value) | .name) as $case
        | first($union.cases[] | select(.when.case == $case)) // null
        | if . == null then "None" else {member: ., shape: shape} | "\($prefix)\(.member.path)" as $body | .shape.type as $type | part($look; "\($body)."; $body) | (if startswith("new()") then "new \($type)()\(.[5:])" else . end)
            | if $union.bodiless != null then "Some<\($union.type)>(\(.))" else . end end;
    def stated($at): .shape.type as $type | if any($look.values | keys[]; startswith("\($at).")) then $records[.member.part]
        | "\($type).Of(\(native($look; "\($at).")))" + (if $fallible[.name] then ".ThrowIfFail()" else "" end) else "\($type).Default" end;
    def one($at): if .shape.form == "part" then part($look; "\($at)."; $at) elif .shape.form == "union" then chosen elif .shape.form == "stated" then stated($at) else literal($look.values; $at) end;
    properties | . as $property | "\($prefix)\(.member.path)" as $at | {name, text: (if .member | optional then first(($look.rows[$at]?[]? as $entry | part($entry; ""; "") | if startswith("new()") then "new \($property.shape.type)()\(.[5:])" else . end | "Some(\(.))"), "None")
        elif .shape.form == "rows" then "[\([$look.rows[$at]?[]? | unrolled($records[$property.member.part]) as $entry | $property | part($entry; ""; "")] | join(", "))]"
        elif .member.count == null then one($at)
        else (if .counter != null then $look.values["\($prefix)\(.counter)"][0]? // 0 else [$look.values | keys[] | select(startswith("\($at)[")) | ltrimstr("\($at)[") | split("]")[0] | tonumber + 1] | max // 0 end) as $count
            | "[\([range($count) as $index | $property | one("\($at)[\($index)]")] | join(", "))]" end)};

# --- [RECORDS]

def references($package): IN($references | split(";")[]; $package);

def attributes: map(strings) | if . == [] then "" else "[\(join(", "))] " end;

def described: ([.meaning // "", (plain_units[.code // "1"] // empty | "In \(.)")] - [""] | join(". ")) as $text | if $text == "" then null else "Description(\($text | tojson))" end;

def meant: . as $record | if .meaning != null then . else .meaning = (first($records[] | . as $holder | .parameters[] | select(.part == $record.name) | .when // empty | . as $when
    | $holder.parameters[] | select(.path == $when.path) | .cases[] | select(.name == $when.case) | .meaning // empty) // null) end;

def limits: .member as $member | .shape as $shape
    | if $shape.type == "uint" or ($shape.form | IN("quantity", "float", "half", "share", "vector", "whole") | not) then empty
      else (if ($member.least == null and $member.most == null) or ($member.least == -2147483648 and $member.most == 2147483647) then empty
            else "Range(\($member.least | bound($shape.quantity) // "double.NegativeInfinity"), \($member.most | bound($shape.quantity) // "double.PositiveInfinity"))" end),
          (if $member.usual_least == null or (references("Rasm.Editing") | not) then empty else "Usual(\($member.usual_least | bound($shape.quantity)), \($member.usual_most | bound($shape.quantity)))" end) end;

def credits: [(select(.family != null) | "Family = \(.family | tojson)"), (select(.source != null) | "Source = \(.source | tojson)"), (select(.synonyms != null) | "Synonyms = [\(.synonyms | map(tojson) | join(", "))]")]
    | if . == [] then "" else " { \(join(", ")) }" end;

def looks($firsts): . as $record | [.parameters[] | select(.kind == "part" and $types[.part] == null) | .path] as $made | "Preset<\(.name | bound)>" as $preset | "internal static class \(.name | bare)Presets {",
    (.presets[] | . as $look | "    internal static \($preset) \(look($record.name)) { get; } = new(\(.name | tojson), \(.title | tojson), \($record | native($look; "")))\(credits);",
        (select($made != []) | unrolled($record) as $stated | $record | [properties | select(.member.path | IN($made[]))] as $parts | texts($firsts; $stated; "") as $text
            | $parts[] | select(.name == $text.name) | "    internal static \(.type) \($look | look($record.name))\(.name) { get; } = \($text.text);")),
    "",
    "    internal static Seq<\($preset)> All { get; } = [\([.presets[] | look($record.name)] | join(", "))];",
    "}", "";

def record($firsts): . as $record | (.name | bare) as $name | [properties] as $properties | [.presets[]? | look($record.name)] as $looks
    | $firsts[.name] as $first | ($looks != [] and references("Rasm.Imaging")) as $titled
    | ([$properties[].name, "Default", "Presets"] | . - (. - $looks)) as $shared
    | if $shared != [] then error("\(.name) gives a look and a control the name \($shared | join(", "))") else . end
    | (meant | described | select(. != null) | "[\(.)]"),
      "public sealed partial record \($name)\(if $titled then " : INamedValues<\($name)>" else "" end) {",
      "    public static \($name) Default { get; } = new();",
      ((.presets[]? | unrolled($record)) as $look | $record | [texts($firsts; $look; "") | select(.text != $first[.name]) | "\(.name) = \(.text)"]
          | "    public static \($name) \($look | look($record.name)) { get; } = \(if . == [] then "Default" else "new() { \(join(", ")) }" end);"),
      (if $titled | not then empty else "    public static Seq<Preset<\($name)>> Presets { get; } = [",
          (.presets[] | "        new(\(.name | tojson), \(.title | tojson), \(look($record.name)))\(credits),"),
          "    ];",
          "    static Seq<(string Name, \($name) Value)> INamedValues<\($name)>.NamedValues => Presets.Map(static preset => (preset.Title, preset.Value));" end),
      "",
      ($properties[] | "    \([(.member | described), (.title | strings | "Display(Name = \(tojson))"), (stored_units[.member.code // "1"] | strings | "Unit(\(.))"), limits, (.member | select(optional | not) | .count | numbers | "MaxLength(\(.))")] | attributes)public \(.type) \(.name) { get; init; } = \($first[.name]);"),
      "}", "";

def union($record): "public readonly union \(.enumeration | bare)(\(cased($record) | map(shape.type) | join(", ")));", "";

def enumeration: ([described, (if .flags then "Flags" else null end)] | attributes | select(. != "") | rtrimstr(" ")),
    "public enum \(.name | typed | split(".")[-1]) : \(integers[.scalar]) {",
    (.cases[] | "    \([described, (if .title == (.name | spoken) then null else "Display(Name = \(.title | tojson))" end)] | attributes)\(.name | pascal) = \(.value),"),
    "}", "";

# --- [FILLING]

def supplied_type: if .type | test("^(packed|simd)_[a-z]+[234]$") then "System.Numerics.Vector\(.lanes)"
    elif .type | IN("packed_float3x2", "packed_float4x4") then "System.Numerics.Matrix\(.type[-3:])" elif .scalar != null and .kind != "choice" then ({float32: "float", float16: "System.Half"} + integers)[.scalar] else $types[.enumeration // ""] // .type end;

def argued: if . == "source" then "given_source" else . end;

def arguments: [.parameters[] | if gamut or .kind == "color" then {name: "working", type: "Rasm.Imaging.Color.Gamut"}
    elif given or seeded then {name: (.path | argued), type: supplied_type}
    elif optional then {name: "pins", type: "PinnedMemory"}, (.path as $path | $records[.part] | arguments[] | if IN(.name; "working", "pins") then . else .name = "\($path)_\(.name)" end)
    elif .kind == "rows" then {name: "pins", type: "PinnedMemory"}, (.path as $path | $records[.part] | arguments[] | if IN(.name; "working", "pins") then . else error("\($path) lists records of which a draw supplies \(.name)") end)
    elif .kind == "part" and $types[.part] == null then .path as $path | $records[.part] | arguments[] | if IN(.name; "working", "pins") then . else .name = "\($path)_\(.name)" end
    else empty end] | reduce .[] as $argument ([]; if any(.[]; .name == $argument.name) then . else . + [$argument] end);

def called($value): .path as $path | "\($value).Parameters(\([$records[.part] | arguments[] | if IN(.name; "working", "pins") then .name else "\($path)_\(.name)" end] | join(", ")))";

def valued: . as $member | .path as $path | (.path | pascal) as $name
    | if gamut then "working.Parameters()" elif given or seeded then $path | argued | escaped
      elif .counts != null then "(\(integers[.scalar]))source.\(.counts | pascal).Count"
      else shape as $shape | (.scalar // "") as $scalar_name | integers[$scalar_name] as $scalar
          | def read($value): if $shape.form == "quantity" then "(\({float16: "System.Half"}[$scalar_name] // "float"))\($value).\($shape.quantity.to)"
                elif $shape.form == "half" then "(System.Half)\($value)"
                elif $shape.form == "color" then "working.Linear(\($value))\(if $member.lanes == 4 then "" else ".AsVector3()" end)"
                elif $shape.form == "stated" then "\($value).Parameters()"
                elif $shape.form | IN("part", "rows") then $member | called($value)
                elif $shape.form == "choice" then if $types[$member.enumeration] != null then $value else "(\($member.enumeration))\($value)" end
                elif $shape.form == "share" then "(float)\($value)"
                elif $shape.form == "truth" then "\($value) ? (\($scalar))1 : (\($scalar))0"
                elif $shape.form == "whole" and $shape.type != $scalar then "(\($scalar))\($value)"
                else $value end;
            if optional then "pins.Of<\(.part)>(source.\($name).Map(held => (ReadOnlyMemory<\(.part)>)new[] { \(read("held")) }).IfNone(default(ReadOnlyMemory<\(.part)>)))"
            elif $shape.form == "rows" then "new() { first = pins.Of<\(.part)>(source.\($name).Map(held => \(read("held"))).ToArray()), count = (uint)source.\($name).Count }"
            elif .count != null then read("held") as $read | if $read == "held" then "source.\($name).ToArray()" else "source.\($name).Map(held => \($read)).ToArray()" end
            elif (.lanes // 1) > 1 and ($shape.form | IN("color", "vector") | not) then "new\(if (.type // "") | startswith("simd_") then " Vector\(.lanes)" else "" end)(\([lanes[] | read("source.\($name)\(pascal)")] | join(", ")))"
            else read("source.\($name)") end end;

def filled: valued as $value | if (.type // "") | startswith("simd_") then "\($value).AsVector128()\(if .lanes == 2 then ".GetLower()" else "" end)" else $value end;

def stated: . as $record | [properties | select(.follows) | .local = (.name | (.[:1] | ascii_downcase) + .[1:])] as $numbers
    | "    internal static (\(.name) Record, Seq<Rasm.Imaging.Patterns.FieldPart.Following> Follows) Stated(\(["this \(.name | typed) source", (arguments[] | "\(.type) \(.name | escaped)")] | join(", "))) {",
      ($numbers[] | (if .shape.form | IN("color", "vector") then .member.lanes else 1 end) as $lanes
          | ({color: "held => new(working.Linear(held).AsVector3(), 0f)", vector: (if $lanes == 4 then "static held => held" else "static held => new(held\([range($lanes; 4) | ", 0f"] | add))" end), quantity: "static held => new((float)held.\(.shape.quantity.to? // ""))", share: "static held => new((float)held)"}[.shape.form] // "static held => new(held)") as $native
          | "        StatedNumber \(.local | escaped) = source.\(.name).Stated(\(.member.offset + 4 * .lane), \($lanes)u, \($native));"),
      "        return (new() {",
      (.parameters[] | . as $member | [$numbers[] | select(.member.path == $member.path)] as $held | "            \(.path | escaped) = \(if $held == [] then filled
          elif $held | length > 1 then "new(\($held | map("\(.local | escaped).Value.X") | join(", ")))"
          else $held[0] | "\(.local | escaped).Value\(if .member.type == "packed_quaternion" then ".AsQuaternion()" elif .shape.form | IN("color", "vector") then (if .member.lanes == 4 then "" else ".AsVector\(.member.lanes)()" end) else ".X" end)" end),"),
      "        }, \(if $numbers == [] then "[]" else $numbers | map("\(.local | escaped).Follows") | join(" + ") end));",
      "    }";

def selected($record; $anonymous): (.path | escaped) as $path | (.path | pascal) as $name | .enumeration as $enumeration | bodiless($record) as $bodiless | cased($record)
    | (if $bodiless == null then "" else " \($record.name)._Anonymous\($anonymous)_e__Union" end) as $union
    | "switch { \(map("\(shape.type) => \($enumeration).\(.when.case | escaped)") | join(", ")) }" as $kinds
    | "switch { \(map("\(shape.type) held => new\(if $bodiless == null then "()" else $union end) { \(.path | escaped) = \(called("held")) }") | join(", ")) }" as $bodies
    | if $bodiless == null then "            \($path) = source.\($name) \($kinds),", "            Anonymous\($anonymous) = source.\($name) \($bodies),"
      else "            \($path) = source.\($name).Map(chosen => chosen \($kinds)).IfNone(\($enumeration).\($bodiless | escaped)),",
          "            Anonymous\($anonymous) = source.\($name).Map(chosen => chosen \($bodies)).IfNone(default(\($union[1:])))," end;

def missing: . as $record | [.parameters[] | select(.count != null) | .path as $path | select(any($record.parameters[]; .counts == $path) | not)] as $lists
    | if ($lists | length) == 1 and all(.parameters[] | select(.count == null); .kind == "number" and (.least // 0) > 0) then "source.\($lists[0].path | pascal).IsEmpty ? default : " else "" end;

def filling: choices as $choices | . as $record | "    internal static \(.name) Parameters(\(["this \(.name | typed) source", (arguments[] | "\(.type) \(.name | escaped)")] | join(", ")))",
    "        => \(missing)new() {",
    (.parameters[] | select(.when == null) | . as $member | ($choices | index([$member.path])) as $index
        | if $index != null then selected($record; if $index == 0 then "" else $index end) else "            \(.path | escaped) = \(filled)," end),
    "        };";

# --- [OUTPUT] ---------------------------------------------------------------------------

(def authored($name): if has($name) then . else .[$name] = true | reduce ($records[$name].parameters[] | select(given or seeded | not) | .part // empty) as $part (.; authored($part)) end;
    reduce ($records[] | select((.presets // []) != [] or (.name | in($renamed))) | .name) as $name ({}; authored($name))) as $authored
| [$records[] | select($space != $namespace and $authored[.name] and $spaces[.name] == $space and $types[.name] == null)] as $listed
| def settled($name): if has($name) or $types[$name] != null then . else reduce ($records[$name].parameters[] | select(given or seeded | not) | .part // empty) as $part (.; settled($part)) | . as $firsts
      | .[$name] = ($records[$name] | . as $record | [texts($firsts; .presets[0] // {values: {}} | unrolled($record); "")] | map({key: .name, value: .text}) | from_entries) end;
  def declared: (reduce $listed[].name as $name ({}; settled($name))) as $firsts | ($listed[] | . as $record | choices as $choices | .parameters[] | select(IN(.path; $choices[])) | union($record)),
      ([($listed[] | choices as $choices | .parameters[] | select((IN(.path; $choices[]) or given) | not) | .enumeration // empty), ($types | keys[])] | unique[] | select(typed | startswith("\($space).") and (ltrimstr("\($space).") | contains(".") | not)) | $enumerations[.] // empty | enumeration),
      ($listed[] | record($firsts));
  def chosen: ($named[] | select(.[2] == "true" and (.[1] | startswith("\($references | split(";")[-1])."))) | $records[.[0]] // empty | select($spaces[.name] == $space)
      | (reduce (.parameters[] | select(given or seeded | not) | .part // empty) as $part ({}; settled($part))) as $firsts | looks($firsts));
  def filled(fill): "internal static unsafe class \($space | split(".") | last)Parameters {", ($listed[] | fill), "}";
  ($form | split(";")) as $forms | ($forms != ["Parameters"]) as $declares | ($forms != ["Records"]) as $fills | ([chosen] != []) as $chooses
| [(select($declares) | "System.ComponentModel", "System.ComponentModel.DataAnnotations", (select(references("Rasm.Editing")) | "Rasm.Editing.Properties")),
    (select(($declares or $chooses) and references("Rasm.Imaging")) | "Rasm.Imaging"),
    (select($fills) | "System.Numerics", "System.Runtime.Intrinsics", "Rasm.ClangSharp", ($usings | split(";")[] | select(. != "")))] as $imports
| "namespace \(if $declares then $space else $namespace end);", "", ($imports | unique[] | "using \(.);"), "", (select($declares) | declared), chosen, (select($fills and $listed != []) | filled(if [properties | select(.follows)] == [] then filling else stated end))
