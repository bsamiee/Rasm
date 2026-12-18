# [TRZ3110]

Throwing member with a `Try` sibling, call the `Try` form.

Only `ContainsKey` or a successful `TryGetValue` on the same receiver and key establishes membership. Remove can return true after deleting the entry. A forwarding method can also return on success and throw on failure in separate statements.

## [01]-[REPORTS]

```csharp
int count = int.Parse(text);
int value = entries[key];
int missing = entries.Remove(key) ? entries[key] : 0;
```

## [02]-[KEEPS]

```csharp
int count = int.TryParse(text, out int parsed) ? parsed : 0;
int value = entries.ContainsKey(key) ? entries[key] : 0;
```
