# [TRZ1020]

Stored flag repeats the failure outcome.

Field initializers can test a constructor input another readonly member stores, provided both members are fixed at construction. Every constructor must derive both members from one value. Snapshots of mutable state can hold independent information.

## [01]-[REPORTS]

```csharp
internal sealed class Outcome(Option<Error> failure) {
    private readonly Option<Error> _failure = failure;
    private readonly bool _failed = failure.IsSome;
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Outcome(Option<Error> failure) {
    private readonly Option<Error> _failure = failure;
}
```
