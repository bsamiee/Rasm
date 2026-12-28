"using Rasm.Imaging.Media;", "using Rasm.Imaging.Relief;", "using Rasm.Imaging.Shading;", "", "namespace Rasm.Materials;", "", "public static class MaterialPresets {",
(.records[] | .name as $record | .presets[]?.name | "    public static MaterialPreset<\($record)> \($record)_\(.) { get; } = new(\"\(.)\");"),
"}"
