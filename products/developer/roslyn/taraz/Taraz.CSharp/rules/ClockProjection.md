# [TRZ3031]

NodaTime clock built over `TimeProvider` for one read, read the provider.

Reading `UtcDateTime` from `GetUtcNow` and converting it to an Instant yields the same instant as `GetCurrentInstant`. A local or unspecified DateTime has different semantics.

## [01]-[REPORTS]

```csharp
Instant now = time.ToClock().GetCurrentInstant();
Instant utc = Instant.FromDateTimeUtc(time.GetUtcNow().UtcDateTime);
```

## [02]-[KEEPS]

```csharp
IClock clock = time.ToClock();
```
