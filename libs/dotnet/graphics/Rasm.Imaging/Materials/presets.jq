"using Rasm.Imaging.Shading;", "", "namespace Rasm.Imaging.Materials;", "", "public static class MaterialPresets {",
((.stages + .parts)[] | .name as $record | .presets[].name | "    public static \($record) \($record)_\(.) => MaterialListing.Preset<\($record)>(\"\(.)\");"),
"}"
