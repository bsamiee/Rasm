include "declarations";

# --- [VALUES] ---------------------------------------------------------------------------

def integer: "int32" | whole;
def integers: {uint32: "uint", int32: "int", uint16: "ushort", uint8: "byte"};
def stored_units: {"a": "UnitsNet.Units.DurationUnit.JulianYear"};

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

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NAMES]

def pascal: reduce (gsub("\\W+"; "_") | split("_")[] | select(. != "") | (.[:1] | ascii_upcase) + .[1:]) as $word (""; if test("\\d$") and ($word | test("^\\d")) then "\(.)_\($word)" else . + $word end);
def spoken: gsub("_"; " ") | (.[:1] | ascii_upcase) + .[1:];
def plain: sub("^(imaging|effect|shading|metal|simulation)_"; ""; "i") | sub("_parameters$"; "");
def escaped: if IN("as", "base", "checked", "event", "fixed", "in", "interface", "is", "lock", "new", "object", "operator", "out", "params", "ref", "string") then "@\(.)" else . end;

def bare($book): $book.renamed[.] // (plain as $name | ($name | sub("_code$"; "") | pascal) as $short | if ($name | endswith("_code")) and any($book.records[]; .name | plain | pascal == $short) then $name | pascal else $short end);
def typed($book): $book.types[.] // "\($book.spaces[.] // error("\(.) stands in a header no RecordHeader row names")).\(bare($book))";
def binding($book): . as $name | if $book.types[$name] // "" | endswith(".\($name)") then $book.types[$name] elif $book.spaces[$name] | IN($namespace, $book.projects[-1], ($space | select($book.declares and $book.fills))) then "\($book.spaces[$name]).\($name)" else "Rasm.Imaging.Shading.\($name)" end;

# --- [SHAPES]

def seeded: .part == "shading_random_seed";
def gamut: .type == "shading_color_gamut";
def given: .supplied or gamut or (.kind | IN("picture", "guide", "response", "field"));

def quantity: (.code // "1") as $code | if ($code | startswith("{") or IN("1", "J.m-2", "kg.m-4", "kg.m-3.s-1", "m2.kg-1", "mg.m-2.d-1", "W.m-2.sr-1", "W.m-3.sr-1")) or stored_units[$code] != null then null
    else quantities[$code] // error("\(.path) is in \($code), which no quantity holds") end;

def shape($book): quantity as $quantity | (.part // .enumeration) as $stated
    | if seeded then {type: "int", form: "seed"}
      elif $stated != null then {type: ($stated | typed($book)), form: (if .kind == "part" and $book.types[$stated] != null then "stated" else .kind end)}
      elif .kind == "color" then {type: "Wacton.Unicolour.Unicolour", form: "color"}
      elif .scalar == "float32" and .lanes > 1 and .lane_names == null and ($quantity == null or .count != null) then {type: "System.Numerics.Vector\(.lanes)", form: "vector"}
      elif $quantity != null then {type: $quantity.type, form: "quantity", $quantity}
      elif .code == "{short_side}" and .least >= 0 then {type: "Rasm.Imaging.Pixels.ShortSideLength", form: "share"}
      elif .scalar == "float32" then {type: "float", form: "float"}
      elif .scalar == "float16" then {type: "float", form: "half"}
      elif .least == 0 and .most == 1 then {type: "bool", form: "truth"}
      else {type: (if .scalar == "uint32" and (.most == null or .most > integer.most) then "uint" else "int" end), form: "whole"} end;

def optional: .kind == "rows" and .pointer == true and .count == 1;
def choices: [.parameters[].when.path // empty] | unique;
def lanes: .lane_names // ["x", "y", "z", "w"][:.lanes];

def cased($record): .path as $path | [.cases[].name as $case | $record.parameters[] | select(.when.path == $path and .when.case == $case)];

def bodiless($record): .path as $path | [.cases[].name] - [cased($record)[].when.case]
    | if length > 1 then error("\($record.name).\($path) gives \(join(" and ")) no member, and an absent choice states one alone") else .[0] end;

def properties($book): . as $record | choices as $choices | .parameters[] | select((given or .counts != null or .when != null) | not) | . as $member
    | (if IN(.path; $choices[]) then {type: (.enumeration | typed($book)), form: "union", cases: cased($record), bodiless: bodiless($record)} else shape($book) end) as $shape | (.path | pascal) as $name
    | {$name, $member, $shape, lane: 0, upright: IN("\($record.name).\($member.path)"; $book.upright[]), type: $shape.type, title: (if .title == (.path | spoken) then null else .title end)}
    | if ($member | optional) or $shape.bodiless != null then .type = "Option<\($shape.type)>" elif $member.kind == "rows" or $member.count != null then .type = "Seq<\($shape.type)>" | .counter = (first($record.parameters[] | select(.counts == $member.path) | .path) // null) else . end
    | if ($member.lanes // 1) == 1 or ($shape.form | IN("color", "vector")) then .
      elif $member.count != null then error("\($record.name).\($member.path) lists vectors of \($shape.type), which no property states")
      else ($member | lanes | to_entries[]) as $lane | .name = $name + ($lane.value | pascal) | .lane = $lane.key | .title = null end
    | select($form == "Followed" and ($record.name | IN($book.fixed[]) | not) and .member.count == null and (.member.kind | IN("number", "color")) and (.shape.form | IN("color", "float", "quantity", "share", "vector"))) |= (.follows = true | .type = "Followed<\(.type)>");

def look($book; $record): .name | pascal | if test("^\\d") then ($record | bare($book) | [scan("[A-Z][^A-Z]*")][-1]) + . else . end
    | . as $look | if IN("Default", "Presets") or ($book.types[$record] == null and any($book.records[$record] | properties($book); .name == $look)) then . + "Look" else . end;

# --- [LITERALS]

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

def native($book; $look; $prefix): "new() { \([.parameters[] | . as $member | "\($prefix)\(.path)" as $at
    | (if .kind == "part" then select(any($look.values | keys[]; startswith("\($at)."))) | $book.records[.part] | native($book; $look; "\($at).")
       else $look.values[$at] // empty | arrays | if $member.kind == "choice" then "(\($book.types[$member.enumeration] // ($member.enumeration | if $form == "Parameters" then . else binding($book) end)))\(.[0])"
           else map(figure({float32: "f", uint32: "u"}[$member.scalar] // "")) | if length == 1 then .[0] else "new(\(join(", ")))" end end end)
    | "\($member.path | escaped) = \(.)"] | join(", ")) }";

def unrolled($book; $record): def lists($prefix): .parameters[] | "\($prefix)\(.path)" as $at | if .count != null then {$at, lanes: (.lanes // 1)} elif .kind == "part" then $book.records[.part] // empty | lists("\($at).") else empty end;
    .values as $values | reduce ($record | lists("") | select(($values[.at] | type) == "array")) as {$at, $lanes} (.;
        .values += ([range(($values[$at] | length) / $lanes) as $index | {"\($at)[\($index)]": $values[$at][$index * $lanes:][:$lanes]}] | add // {}));

def texts($book; $firsts; $look; $prefix): def changed($look; $prefix): $firsts[.name] as $first
        | [texts($book; $firsts; $look; $prefix) | select(.text != $first[.name]) | "\(.name) = \(.text)"];
    def part($look; $prefix; $place): .shape.type as $type | $book.records[.member.part] as $part | ($part | changed($look; $prefix)) as $changes
        | (($look.bases // {})[$place] | strings | . as $name | first($part.presets[]? | select(.name == $name))) // null
        | if $changes == [] then "new()" elif . != null and (. as $base | $part | changed($base; "")) == $changes then "\($type).\(look($book; $part.name))" else "new() { \($changes | join(", ")) }" end;
    def chosen: .shape as $union | "\($prefix)\(.member.path)" as $at | ($look.values[$at][0]? // 0) as $value | first(.member.cases[] | select(.value == $value) | .name) as $case
        | first($union.cases[] | select(.when.case == $case)) // null
        | if . == null then "None" else {member: ., shape: shape($book)} | "\($prefix)\(.member.path)" as $body | .shape.type as $type | part($look; "\($body)."; $body) | (if startswith("new()") then "new \($type)()\(.[5:])" else . end)
            | if $union.bodiless != null then "Some<\($union.type)>(\(.))" else . end end;
    def stated($at): .shape.type as $type | if any($look.values | keys[]; startswith("\($at).")) then $book.records[.member.part]
        | "\($type).Of(\(native($book; $look; "\($at).")))" + (if $book.named[.name].fallible then ".ThrowIfFail()" else "" end) else "\($type).Default" end;
    def one($at): if .shape.form == "part" then part($look; "\($at)."; $at) elif .shape.form == "union" then chosen elif .shape.form == "stated" then stated($at) else literal($look.values; $at) end;
    properties($book) | . as $property | "\($prefix)\(.member.path)" as $at | {name, text: (if .member | optional then first(($look.rows[$at]?[]? as $entry | part($entry; ""; "") | if startswith("new()") then "new \($property.shape.type)()\(.[5:])" else . end | "Some(\(.))"), "None")
        elif .shape.form == "rows" then "[\([$look.rows[$at]?[]? | unrolled($book; $book.records[$property.member.part]) as $entry | $property | part($entry; ""; "")] | join(", "))]"
        elif .member.count == null then one($at)
        else (if .counter != null then $look.values["\($prefix)\(.counter)"][0]? // 0 else [$look.values | keys[] | select(startswith("\($at)[")) | ltrimstr("\($at)[") | split("]")[0] | tonumber + 1] | max // 0 end) as $count
            | "[\([range($count) as $index | $property | one("\($at)[\($index)]")] | join(", "))]" end)};

# --- [RECORDS]

def references($book; $package): IN($book.projects[]; $package);
def attributes: map(strings) | if . == [] then "" else "[\(join(", "))] " end;

def limits($book): .member as $member | .shape as $shape
    | if $shape.type == "uint" or ($shape.form | IN("quantity", "float", "half", "share", "vector", "whole") | not) then empty
      else (if ($member.least == null and $member.most == null) or ($member | {least, most}) == integer then empty
            else "Range(\($member.least | bound($shape.quantity) // "double.NegativeInfinity"), \($member.most | bound($shape.quantity) // "double.PositiveInfinity"))" end),
          (if $member.usual_least == null or (references($book; "Rasm.Editing") | not) then empty else "Usual(\($member.usual_least | bound($shape.quantity)), \($member.usual_most | bound($shape.quantity)))" end) end;

def credits: [(select(.family != null) | "Family = \(.family | tojson)"), (select(.source != null) | "Source = \(.source | tojson)"), (select(.synonyms != null) | "Synonyms = [\(.synonyms | map(tojson) | join(", "))]")]
    | if . == [] then "" else " { \(join(", ")) }" end;

def looks($book; $firsts): . as $record | [.parameters[] | select(.kind == "part" and $book.types[.part] == null) | .path] as $made | "Preset<\(.name | binding($book))>" as $preset | "internal static class \(.name | bare($book))Presets {",
    (.presets[] | . as $look | "    internal static \($preset) \(look($book; $record.name)) { get; } = new(\(.name | tojson), \(.title | tojson), \($record | native($book; $look; "")))\(credits);",
        (select($made != []) | unrolled($book; $record) as $stated | $record | [properties($book) | select(.member.path | IN($made[]))] as $parts | texts($book; $firsts; $stated; "") as $text
            | $parts[] | select(.name == $text.name) | "    internal static \(.type) \($look | look($book; $record.name))\(.name) { get; } = \($text.text);")),
    "",
    "    internal static Seq<\($preset)> All { get; } = [\([.presets[] | look($book; $record.name)] | join(", "))];",
    "}", "";

def record($book; $firsts): . as $record | (.name | bare($book)) as $name | [properties($book)] as $properties | [.presets[]? | look($book; $record.name)] as $looks
    | $firsts[.name] as $first | ($looks != [] and references($book; "Rasm.Imaging")) as $titled
    | ([$properties[].name, "Default", "Presets"] | . - (. - $looks)) as $shared
    | if $shared != [] then error("\(.name) gives a look and a control the name \($shared | join(", "))") else . end
    | "public sealed partial record \($name)\(if $titled then " : INamedValues<\($name)>" else "" end) {",
      "    public static \($name) Default { get; } = new();",
      ((.presets[]? | unrolled($book; $record)) as $look | $record | [texts($book; $firsts; $look; "") | select(.text != $first[.name]) | "\(.name) = \(.text)"]
          | "    public static \($name) \($look | look($book; $record.name)) { get; } = \(if . == [] then "Default" else "new() { \(join(", ")) }" end);"),
      (if $titled | not then empty else "    public static Seq<Preset<\($name)>> Presets { get; } = [",
          (.presets[] | "        new(\(.name | tojson), \(.title | tojson), \(look($book; $record.name)))\(credits),"),
          "    ];",
          "    static Seq<(string Name, \($name) Value)> INamedValues<\($name)>.NamedValues => Presets.Map(static preset => (preset.Title, preset.Value));" end),
      "",
      ($properties[] | "    \([(.title | strings | "Display(Name = \(tojson))"), (stored_units[.member.code // "1"] | strings | "Unit(\(.))"), limits($book)] | attributes)public \(.type) \(.name) { get; init; } = \($first[.name]);"),
      "}", "";

def union($book; $record): "public readonly union \(.enumeration | bare($book))(\(cased($record) | map(shape($book).type) | join(", ")));", "";

def enumeration($book): (select(.flags) | "[Flags]"),
    "public enum \(.name | typed($book) | split(".")[-1]) : \(integers[.scalar]) {",
    (.cases[] | "    \([(select(.title != (.name | spoken)) | "Display(Name = \(.title | tojson))")] | attributes)\(.name | pascal) = \(.value),"),
    "}", "";

# --- [FILLING]

def supplied_type($book): if .type | test("^(packed|simd)_[a-z]+[234]$") then "System.Numerics.Vector\(.lanes)"
    elif .type | IN("packed_float3x2", "packed_float4x4") then "System.Numerics.Matrix\(.type[-3:])" elif .scalar != null and .kind != "choice" then ({float32: "float", float16: "System.Half"} + integers)[.scalar] else $book.types[.enumeration // ""] // .type end;

def argued: if . == "source" then "given_source" else . end;

def scoped($member): if IN(.name; "working", "pins") then .
    elif $member.kind == "rows" and ($member | optional | not) then error("\($member.path) lists records of which a draw supplies \(.name)")
    else .name = "\($member.path)_\(.name)" end;

def arguments($book): reduce (.parameters[] | if gamut or .kind == "color" then {name: "working", type: "Rasm.Imaging.Color.Gamut"}
    elif given or seeded then {name: (.path | argued), type: supplied_type($book)}
    elif .kind == "rows" or (.kind == "part" and $book.types[.part] == null) then (select(.kind == "rows") | {name: "pins", type: "PinnedMemory"}),
        (. as $member | $book.records[.part] | arguments($book)[] | scoped($member))
    else empty end) as $argument ({}; .[$argument.name] //= $argument) | [.[]];

def called($book; $value): . as $member | "\($value).Parameters(\([$book.records[.part] | arguments($book)[] | scoped($member) | .name | escaped] | join(", ")))";

def valued($book): . as $member | .path as $path | (.path | pascal) as $name
    | if gamut then "working.Parameters()" elif given or seeded then $path | argued | escaped
      elif .counts != null then "(\(integers[.scalar]))source.\(.counts | pascal).Count"
      else shape($book) as $shape | (.scalar // "") as $scalar_name | integers[$scalar_name] as $scalar
          | def read($value): if $shape.form == "quantity" then "(\({float16: "System.Half"}[$scalar_name] // "float"))\($value).\($shape.quantity.to)"
                elif $shape.form == "half" then "(System.Half)\($value)"
                elif $shape.form == "color" then "working.Linear(\($value))\(if $member.lanes == 4 then "" else ".AsVector3()" end)"
                elif $shape.form == "stated" then "\($value).Parameters()"
                elif $shape.form | IN("part", "rows") then $member | called($book; $value)
                elif $shape.form == "choice" then if $book.types[$member.enumeration] != null then $value else "(\($member.enumeration))\($value)" end
                elif $shape.form == "share" then "(float)\($value)"
                elif $shape.form == "truth" then "\($value) ? (\($scalar))1 : (\($scalar))0"
                elif $shape.form == "whole" and $shape.type != $scalar then "(\($scalar))\($value)"
                else $value end;
            if optional then "pins.Of(source.\($name).Map(held => \(read("held"))).ToNullable())"
            elif $shape.form == "rows" then "new() { first = pins.Of<\(.part)>(source.\($name).Map(held => \(read("held"))).ToArray()), count = (uint)source.\($name).Count }"
            elif .count != null then read("held") as $read | if $read == "held" then "source.\($name).ToArray()" else "source.\($name).Map(held => \($read)).ToArray()" end
            elif (.lanes // 1) > 1 and ($shape.form | IN("color", "vector") | not) then "new\(if (.type // "") | startswith("simd_") then " Vector\(.lanes)" else "" end)(\([lanes[] | read("source.\($name)\(pascal)")] | join(", ")))"
            else read("source.\($name)") end end;

def filled($book): valued($book) as $value | if (.type // "") | startswith("simd_") then "\($value).AsVector128()\(if .lanes == 2 then ".GetLower()" else "" end)" else $value end;

def stated($book): . as $record | [properties($book) | select(.follows) | .local = (.name | (.[:1] | ascii_downcase) + .[1:])] as $numbers
    | "    internal static (\(.name) Record, Seq<Rasm.Imaging.Patterns.FieldPart.Following> Follows) Stated(\(["this \(.name | typed($book)) source", (arguments($book)[] | "\(.type) \(.name | escaped)")] | join(", "))) {",
      ($numbers[] | (if .shape.form | IN("color", "vector") then .member.lanes else 1 end) as $lanes
          | ({color: "held => new(working.Linear(held).AsVector3(), 0f)", vector: (if $lanes == 4 then "static held => held" else "static held => new(held\([range($lanes; 4) | ", 0f"] | add))" end), quantity: "static held => new((float)held.\(.shape.quantity.to? // ""))", share: "static held => new((float)held)"}[.shape.form] // "static held => new(held)") as $native
          | "        StatedNumber \(.local | escaped) = source.\(.name).Stated(\(.member.offset + 4 * .lane), \($lanes)u, \($native));"),
      "        return (new() {",
      (.parameters[] | . as $member | [$numbers[] | select(.member.path == $member.path)] as $held | "            \(.path | escaped) = \(if $held == [] then filled($book)
          elif $held | length > 1 then "new(\($held | map("\(.local | escaped).Value.X") | join(", ")))"
          else $held[0] | "\(.local | escaped).Value\(if .member.type == "packed_quaternion" then ".AsQuaternion()" elif .shape.form | IN("color", "vector") then (if .member.lanes == 4 then "" else ".AsVector\(.member.lanes)()" end) else ".X" end)" end),"),
      "        }, \($numbers | map("\(.local | escaped).Follows") | join(" + ")));",
      "    }";

def selected($book; $record; $anonymous): (.path | escaped) as $path | (.path | pascal) as $name | .enumeration as $enumeration | bodiless($record) as $bodiless | cased($record)
    | (if $bodiless == null then "" else " \($record.name)._Anonymous\($anonymous)_e__Union" end) as $union
    | "switch { \(map("\(shape($book).type) => \($enumeration).\(.when.case | escaped)") | join(", ")) }" as $kinds
    | "switch { \(map("\(shape($book).type) held => new\(if $bodiless == null then "()" else $union end) { \(.path | escaped) = \(called($book; "held")) }") | join(", ")) }" as $bodies
    | if $bodiless == null then "            \($path) = source.\($name) \($kinds),", "            Anonymous\($anonymous) = source.\($name) \($bodies),"
      else "            \($path) = source.\($name).Map(chosen => chosen \($kinds)).IfNone(\($enumeration).\($bodiless | escaped)),",
          "            Anonymous\($anonymous) = source.\($name).Map(chosen => chosen \($bodies)).IfNone(default(\($union[1:])))," end;

def missing: . as $record | [.parameters[] | select(.count != null) | .path as $path | select(any($record.parameters[]; .counts == $path) | not)] as $lists
    | if ($lists | length) == 1 and all(.parameters[] | select(.count == null); .kind == "number" and (.least // 0) > 0) then "source.\($lists[0].path | pascal).IsEmpty ? default : " else "" end;

def filling($book): choices as $choices | . as $record | "    internal static \(.name) Parameters(\(["this \(.name | typed($book)) source", (arguments($book)[] | "\(.type) \(.name | escaped)")] | join(", ")))",
    "        => \(missing)new() {",
    (.parameters[] | select(.when == null) | . as $member | ($choices | index([$member.path])) as $index
        | if $index != null then selected($book; $record; if $index == 0 then "" else $index end) else "            \(.path | escaped) = \(filled($book))," end),
    "        };";

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

($types | INDEX(scan("[^\r\n]+") | split(" ") as [$name, $type, $looks, $fallible, $scope]
    | select(($scope // "") | IN("", $space)) | {$name, $type, $looks, fallible: ($fallible == "true")}; .name)) as $named
| ($headers | gsub("\\\\"; "/") | [scan("[^\r\n]+") | capture("^(?<value>\\S+) (?<key>.+)$")] | from_entries) as $header_spaces
| (.records | INDEX(.name)) as $records
| (.enumerations | INDEX(.name)) as $enumerations
| {
    $records, $enumerations, $named,
    projects: ($references | split(";")),
    scopes: ($scopes | split(";")),
    fixed: ($fixed | split(";")),
    upright: ($upright | split(";")),
    declares: ($form != "Parameters"),
    fills: ($form != "Records"),
    types: ($named | map_values(select(.looks != "name") | .type)),
    renamed: ($named | map_values(select(.looks == "name") | .type | split(".") | last)),
    spaces: ($records + $enumerations | map_values($header_spaces[.header // ""]))
} as $book
| (def scope: strings | (select(IN($book.scopes[])) // null);
    def authored($name): if has($name) then . else .[$name] = true | reduce ($book.records[$name].parameters[] | select(given or seeded | not) | .part // empty) as $part (.; authored($part)) end;
    reduce ($book.records[] | select((.presets // []) != [] or (.name | in($book.renamed))) | .name | select(($book.spaces[.] | scope) == ($space | scope))) as $name ({}; authored($name))) as $authored
| [$book.records[] | select($space != $namespace and $authored[.name] and $book.spaces[.name] == $space and $book.types[.name] == null)] as $listed
| def settled($name): if has($name) or $book.types[$name] != null then . else reduce ($book.records[$name].parameters[] | select(given or seeded | not) | .part // empty) as $part (.; settled($part)) | . as $firsts
      | .[$name] = ($book.records[$name] | . as $record | INDEX(texts($book; $firsts; .presets[0] // {values: {}} | unrolled($book; $record); ""); .name) | map_values(.text)) end;
  def declared: (reduce $listed[].name as $name ({}; settled($name))) as $firsts | ($listed[] | . as $record | choices as $choices | .parameters[] | select(IN(.path; $choices[])) | union($book; $record)),
      ([($listed[] | choices as $choices | .parameters[] | select((IN(.path; $choices[]) or given) | not) | .enumeration // empty), ($book.types | keys[])] | unique[] | select(typed($book) | startswith("\($space).") and (ltrimstr("\($space).") | contains(".") | not)) | $book.enumerations[.] // empty | enumeration($book)),
      ($listed[] | record($book; $firsts));
  def chosen: ($book.named[] | select(.looks == "true" and (.type | startswith("\($book.projects[-1])."))) | $book.records[.name] // empty | select($book.spaces[.name] == $space)
      | (reduce (.parameters[] | select(given or seeded | not) | .part // empty) as $part ({}; settled($part))) as $firsts | looks($book; $firsts));
  def parameters(fill): "internal static unsafe class \($space | split(".") | last)Parameters {", ($listed[] | fill), "}";
  [chosen] as $chosen
| [(select($book.declares) | "System.ComponentModel.DataAnnotations", (select(references($book; "Rasm.Editing")) | "Rasm.Editing.Properties")),
    (select(($book.declares or $chosen != []) and references($book; "Rasm.Imaging")) | "Rasm.Imaging"),
    (select($book.fills) | "System.Numerics", "System.Runtime.Intrinsics", "Rasm.ClangSharp", ($usings | split(";")[] | select(. != "")))] as $imports
| "namespace \(if $book.declares then $space else $namespace end);", "", ($imports | unique[] | "using \(.);"), "", (select($book.declares) | declared), $chosen[], (select($book.fills and $listed != []) | parameters(if [properties($book) | select(.follows)] == [] then filling($book) else stated($book) end))
