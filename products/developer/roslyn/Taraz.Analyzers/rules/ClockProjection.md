# [CLOCK_PROJECTION]

`TRZ3031` reports when a `TimeProvider` is adapted to read a single instant or zone that NodaTime can project directly.

## [01]-[REPORTED]

```csharp
Instant now = clock.ToClock().GetCurrentInstant();
DateTimeZone zone = clock.ToZonedClock().Zone;
```

## [02]-[REBUILT]

```csharp
Instant now = clock.GetCurrentInstant();
DateTimeZone zone = BclDateTimeZone.FromTimeZoneInfo(clock.LocalTimeZone);
```

Both instant forms dispatch to the provider's virtual UTC clock. The zone projection uses the same BCL conversion and reads `LocalTimeZone` once. Keep the adapter when callers rely on its clock interface or bind a calendar for subsequent reads.
