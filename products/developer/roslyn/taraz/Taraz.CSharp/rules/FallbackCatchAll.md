# [TRZ3004]

Catch-all arm or conditional dispatch over an enum, closed type, union or smart enum, name every case.

Cases added later take an older result without a warning. Values from a cast or a deserializer keep their fallback, and `null` takes an arm of its own.

Turn off `IDE0072` beside `TRZ3004`, as it asks for a catch-all arm in a switch naming every member.

## [01]-[REPORTS]

```csharp
int code = mode switch {
    Mode.First => 1,
    _ => throw new InvalidOperationException(),
};

int seek = origin == SeekOrigin.Begin ? 0 : origin == SeekOrigin.Current ? 1 : 2;

internal closed record Work {
    internal sealed record Draft(string Text) : Work;
    internal sealed record Guide(string Text) : Work;
}

string shown = work switch {
    Work.Draft => "draft",
    _ => "other",
};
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

string titled = work switch {
    Work.Draft draft => draft.Text,
    Work other => Shown(other),
};
```
