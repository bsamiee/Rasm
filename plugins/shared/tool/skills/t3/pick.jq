{
    claude: {driver: "claudeAgent", windows: "^(five_hour|seven_day)$"},
    fable: {driver: "claudeAgent", windows: "^(five_hour|seven_day|seven_day_fable)$"},
    codex: {driver: "codex", windows: "^(primary|secondary)$"},
    gemini: {driver: "antigravity", windows: "^gemini-"},
    "google-claude": {driver: "antigravity", windows: "^3p-"}
} as $pools
| ($pools[$ARGS.named.pool // ""] // error("unknown pool: \($ARGS.named.pool // "none"); expected \($pools | keys | join(", "))")) as {$driver, $windows}
| ($ARGS.named.room // 10 | tonumber) as $room
| (now | todate) as $now
| [
    .[]
    | objects
    | select(.driver == $driver and .enabled and .status == "ready" and (.usageLimits.unavailable | not) and (.usageLimits.needsUsageAccess | not))
    | {
        instance: .instanceId,
        read: .usageLimits.checkedAt,
        windows: [.usageLimits.windows[]? | select(.id | strings | test($windows))]
    }
    | select(.windows != [])
    | {
        instance,
        read,
        left: (100 - ([.windows[] | if (.resetsAt // "9999") <= $now then 0 else (.usedPercent // 0) end] | max) | floor),
        resets: ([.windows[] | select(.kind == "weekly") | .resetsAt | strings | select(. > $now)] | min)
    }
    | select(.left >= $room)
]
| sort_by([.resets // "9999", -.left, .instance])[]
| [.instance, .left, .resets // "unstarted", .read]
| @tsv
