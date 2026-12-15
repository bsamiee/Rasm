# [TRZ3110]

Throwing member with a `Try` sibling, call the `Try` form.

## [01]-[REPORTS]

```csharp
int count = int.Parse(text);
int value = entries[key];
```

## [02]-[KEEPS]

```csharp
int count = int.TryParse(text, out int parsed) ? parsed : 0;
int value = entries.ContainsKey(key) ? entries[key] : 0;
```
