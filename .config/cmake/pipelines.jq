# --- [OPERATIONS] -----------------------------------------------------------------------

def implicit_library:
    del(.libraries, .function_descriptors.library_function_descriptors[]?.library)
    | (.. | strings | select(test("^(file|lib):.*#"))) |= sub("^[^#]*#"; "#");

def references($labels):
    def named: $labels[.] // ($labels[ltrimstr("fnd:")] | values | "fnd:\(.)") // .;
    (.. | objects | keys_unsorted[] as $key | select($key | endswith("function_descriptor")) | .[$key] | strings) |= named
    | (.. | objects | .function_descriptors? | arrays | .[] | strings) |= named;

def merged: . as $rows | .[0]
    | (arrays | $rows | add | unique),
      (objects | [$rows[] | to_entries[]] | group_by(.key) | INDEX(.[0].key) | map_values(map(.value) | merged)),
      scalars;

# --- [ENTRY_POINT] ----------------------------------------------------------------------

map(implicit_library) | unique | to_entries | map(.key as $index | .value
    | (INDEX(.function_descriptors[]?[]?.label | strings; .) | map_values("\($index)_\(.)")) as $labels
    | (.function_descriptors[]?[]?.label | strings) |= $labels[.]
    | references($labels))
| merged
