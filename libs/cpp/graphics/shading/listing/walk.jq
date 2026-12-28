def walk($records; $record; $path; $base): $records[$record].parameters[] | . as $member | range(.count // 1) as $index
    | $member | .path = "\($path)\(.path)\(if .count == null then "" else "[\($index)]" end)" | .offset += $base + $index * (.stride // 0) | del(.count, .stride)
    | ., (select(.kind == "part") | walk($records; .part; "\(.path)."; .offset));
