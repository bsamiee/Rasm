# --- [OPERATIONS] -----------------------------------------------------------------------

def table($align):
    [(["[INDEX]", ":-:", (keys[] + 1 | tostring | "[\("0" * (2 - length) + .)]")],
        ((.[0] // error({kind: "no_rows", $__loc__}) | keys_unsorted[]) as $key | ["[\($key | ascii_upcase)]", $align[$key] // ":-", .[][$key]]))
        | map(tostring | split("|") | join("\\|"))
        | (map(length) | max) as $width
        | ({":-": 0, ":-:": 0.5, "-:": 1}[.[1]] // error({kind: "unknown_rule", rule: .[1], $__loc__})) as $shift
        | .[1] |= (split("-") | join("-" * ($width - (add | length))))
        | map(" " * (($width - length) * $shift | floor) + . | . + " " * ($width - length))]
    | transpose[]
    | "| \(join(" | ")) |";

def iec:
    first((["GiB", 3], ["MiB", 2], ["KiB", 1]) as [$unit, $exponent]
        | . * 10 / pow(1024; $exponent)
        | select(. * 1024 | round >= 10240)
        | round
        | "\(. / 10 | floor).\(. % 10) \($unit)") // "\(.) B";

def epoch: sub("\\.[0-9]+"; "") | fromdate;

def duration:
    round
    | first(([86400, 3600, "d", "h"], [3600, 60, "h", "m"], [60, 1, "m", "s"]) as [$whole, $part, $major, $minor]
        | select(. >= $whole)
        | (. % $whole / $part | floor | tostring) as $rest
        | "\(. / $whole | floor)\($major) \("0" * (2 - ($rest | length)) + $rest)\($minor)") // "\(.)s";
