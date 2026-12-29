# --- [OPERATIONS] -----------------------------------------------------------------------

def references:
    .. | objects | keys_unsorted[] as $key | select($key | test("function_descriptors?$")) | .[$key] | (strings, (arrays | .[] | strings));

def implicit_library:
    def plain: .function_descriptors.library_function_descriptors[]? | select(keys == ["label", "name"]);
    del(.libraries, .function_descriptors.library_function_descriptors[]?.library)
    | (INDEX(plain; .label) | map_values("#\(.name)")) as $names
    | (.. | strings | select(test("^(file|lib):.*#"))) |= sub("^[^#]*#"; "#")
    | references |= ($names[ltrimstr("fnd:")] // .)
    | del(plain, (.pipeline_descriptors[]?[]?.required_threads_per_threadgroup | select(. == [0, 0, 0])));

def renamed($labels):
    def named: $labels[.] // ($labels[ltrimstr("fnd:")] | values | "fnd:\(.)") // .;
    (.function_descriptors[]?[]?.label | strings) |= named
    | references |= named;

def merged: . as $rows | .[0]
    | (arrays | $rows | add | unique),
      (objects | [$rows[] | to_entries[]] | group_by(.key) | INDEX(.[0].key) | map_values(map(.value) | merged)),
      scalars;

def shared:
    [.function_descriptors[]? | map(select(.label | strings)) | group_by(del(.label))[]] as $groups
    | renamed($groups | to_entries | map(.key as $id | .value[] | {key: .label, value: "\($id)"}) | from_entries)
    | (.function_descriptors[]?, .pipeline_descriptors[]?) |= unique
    | if any($groups[]; length > 1) then shared else . end;

# --- [ENTRY_POINT] ----------------------------------------------------------------------

map(implicit_library) | unique | to_entries
| map(.key as $index | .value | renamed(INDEX(.function_descriptors[]?[]?.label | strings; .) | map_values("\($index)_\(.)")))
| merged | shared
