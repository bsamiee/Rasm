include "walk";

def flat: (.records | INDEX(.name)) as $records
    | def known: (.supplied | not) and (.kind | IN("number", "color", "choice", "entry", "surface", "word"));
      def control: {scalar, lanes, path, offset, color: (.kind == "color"), meaning: (.meaning // ""), unit: (.unit // 0), code: (.code // "1")}
          + (if .kind == "choice" then {least: (.cases | map(.value) | min), most: (.cases | map(.value) | max), enumeration, cases: (.cases | map({name, value}))} else {least, most, usual_least, usual_most} | with_entries(select(.value != null)) end);
      def stated: .name as $name | [walk($records; $name; ""; 0)] as $rows | {
          name, size, parameters: [$rows[] | select(known) | control], parts: [$rows[] | select(.kind == "part") | {path, offset, part}],
          presets: [.presets // [] | .[] | {name, source, names, values: (.values | with_entries(select(.key as $path | any($rows[]; .path == $path and known))))} | with_entries(select(.value != null))]
      } + (if .role then {role, width, surfaces} else {} end);
      . + {stages: [.records[] | select(.role) | stated], parts: [.records[] | select(.role | not) | stated]};
