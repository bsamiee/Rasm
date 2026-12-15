# [TRZ1020]

Stored flag repeats the failure outcome.

## [01]-[REPORTS]

```csharp
internal sealed class Outcome(Option<Error> failure) {
    private readonly Option<Error> failure = failure;
    private readonly bool failed = failure.IsSome;
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Outcome(Option<Error> failure) {
    private readonly Option<Error> failure = failure;
}
```
