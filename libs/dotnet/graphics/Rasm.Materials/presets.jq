"using Rasm.Imaging.Shading;", "", "namespace Rasm.Materials;", "", "public static class MaterialPresets {",
((.stages + .parts)[] | .name as $record | .presets[].name | "    public static \($record) \($record)_\(.) => MaterialListing.Preset<\($record)>(\"\(.)\");"),
"}"
