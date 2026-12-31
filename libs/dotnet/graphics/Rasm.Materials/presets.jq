# --- [ENTRY_POINTS] ---------------------------------------------------------------------

"namespace Rasm.Materials;", "", "public static class MaterialPresets {",
(.records[] | .name as $record | .presets[]?.name | "    public static MaterialPreset \($record)_\(.) => MaterialListing.Current.Preset(\"\($record)\", \"\(.)\");"),
"}"
