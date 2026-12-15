# [TRZ3031]

NodaTime clock built over `TimeProvider` for one read, read the provider.

## [01]-[REPORTS]

```csharp
Instant now = time.ToClock().GetCurrentInstant();
```

## [02]-[KEEPS]

```csharp
IClock clock = time.ToClock();
```
