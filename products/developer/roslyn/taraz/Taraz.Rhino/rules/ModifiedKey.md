# [TRZ2204]

`KeyEventArgs.Key` and `KeyMonitorEventArgs.Key` hold the pressed key without its modifiers. A shortcut with a modifier equals `KeyData`, which holds both. `IsKeyDown` and `IsKeyUp` compare their first argument with `Key` and take modifiers as a second argument.

Findings cover values every path combines with a modifier, in comparisons, patterns, and `switch` cases. A shortcut supplied at runtime is not reported.

## [01]-[REPORTS]

```csharp
bool save = args.Key == (Keys.Control | Keys.S);
bool undo = args.IsKeyDown(Keys.Control | Keys.Z);
```

## [02]-[KEEPS]

```csharp
bool save = args.KeyData == (Keys.Control | Keys.S);
bool undo = args.IsKeyDown(Keys.Z, Keys.Control);
bool released = args.Key == (shortcut & Keys.KeyMask);
```
