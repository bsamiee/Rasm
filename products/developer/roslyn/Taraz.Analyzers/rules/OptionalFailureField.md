# [TRZ1020]

Stored flag repeats the failure outcome.

A field initializer can test the same constructor input that another readonly member stores. Both members must be fixed at construction. A snapshot of mutable state can carry independent information.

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
