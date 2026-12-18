# [TRZ3002]

Catch-all arm over an enum whose members other arms all name, delete the arm.

Values from a cast or a deserializer can hold an undeclared number, so their fallback stays. Arms captured as source text stay too.

Turn off `CS8524` and `IDE0072` beside `TRZ3002`, as both ask for the arm it deletes.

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
