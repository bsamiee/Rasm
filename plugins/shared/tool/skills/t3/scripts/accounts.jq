input.providerInstances as $instances
| INDEX(inputs | objects | select(.instanceId); .instanceId) as $cache
| $instances
| to_entries[]
| select(.value.enabled != false)
| .key as $instance
| .value as $account
| $cache[$instance] as $probe
| {
    instance: $instance,
    driver: $account.driver,
    name: $account.displayName,
    status: ($probe.status // "uncached"),
    auth: $probe.auth.status,
    checkedAt: $probe.checkedAt,
    usageAt: $probe.usageLimits.checkedAt,
    windows: [$probe.usageLimits.windows[]? | {id, usedPercent, resetsAt}]
}
