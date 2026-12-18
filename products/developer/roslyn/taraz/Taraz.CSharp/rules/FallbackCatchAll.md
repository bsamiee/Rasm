# [TRZ3004]

Catch-all arm or fallback branch hides enum members, name each member.

Names sharing one underlying value leave one case to handle. Callers capturing a written condition keep the original branch.

## [01]-[REPORTS]

```csharp
int code = mode switch {
    Mode.First => 1,
    _ => throw new InvalidOperationException(),
};

int seek = origin == SeekOrigin.Begin ? 0 : origin == SeekOrigin.Current ? 1 : 2;
```

## [02]-[KEEPS]

```csharp
int weekday = day switch {
    DayOfWeek.Monday => 1,
    _ => 0,
};

int guarded = mode switch {
    Mode.First when held => 1,
    _ => 0,
};
```
