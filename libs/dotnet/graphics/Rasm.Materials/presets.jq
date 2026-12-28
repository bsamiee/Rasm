(split("\n") | map(capture("^\\} (?<name>\\w+);$").name)) as $interface
| "using Rasm.Imaging.Relief;", "using Rasm.Imaging.Shading;", "", "namespace Rasm.Materials;", "", "public static class MaterialPresets {",
($listing[0].records[] | .name as $record | select($interface | index([$record]) | not) | .presets[]?.name | "    public static MaterialPreset<\($record)> \($record)_\(.) { get; } = new(\"\(.)\");"),
"}"
