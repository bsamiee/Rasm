# [TRZ3002]

Catch-all arm over an enum whose members other arms all name, delete the arm.

The rule leaves the arms intact when the caller captures the switch as source text.

## [01]-[REPORTS]

```csharp
int code = origin switch {
    SeekOrigin.Begin => 0,
    SeekOrigin.Current => 1,
    SeekOrigin.End => 2,
    _ => 3,
};
```

## [02]-[KEEPS]

```csharp
Mode mode = (Mode)reader.ReadByte();
string name = mode switch {
    Mode.First => "1",
    Mode.Second => "2",
    _ => throw new InvalidDataException($"mode {mode}"),
};
```
