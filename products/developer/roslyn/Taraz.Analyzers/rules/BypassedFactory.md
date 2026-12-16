# [TRZ3042]

Constructor open beside a factory that refuses its arguments, make it private.

A throw in another method or in a deferred callback does not validate a constructor argument. The constructed type must also match the result including its type arguments.

## [01]-[REPORTS]

```csharp
public sealed record Extent(double Low, double High) {
    public static Fin<Extent> From(double low, double high)
        => guard<Error>(low < high, () => Error.New("empty")).ToFin().Map(_ => new Extent(low, high));
}
```

## [02]-[KEEPS]

```csharp
public sealed record Ratio {
    private Ratio(double value) => Value = value;

    public double Value { get; }

    public static Option<Ratio> From(double value) => value > 0d ? Some(new Ratio(value)) : None;
}
```
