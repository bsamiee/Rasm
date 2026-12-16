# [TRZ3121]

Query binds a value only to return it, call `Bind` or `SelectMany`.

The rewrite requires an executable query whose caller does not capture its syntax. The replacement must bind to the same assembly and return the same type.

## [01]-[REPORTS]

```csharp
internal static class Steps {
    internal static IO<int> Next(IO<int> source)
        => from item in source
           from value in IO.pure(item + 1)
           select value;
}
```

## [02]-[KEEPS]

```csharp
internal static class Steps {
    internal static IO<int> Sum(IO<int> source)
        => from item in source
           from value in IO.pure(item + 1)
           select item + value;
}
```
