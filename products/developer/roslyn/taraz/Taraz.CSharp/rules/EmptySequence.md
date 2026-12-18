# [TRZ3137]

`First`, `Last`, and `Single` throw on an empty sequence. `Min`, `Max`, `MinBy`, and `MaxBy` also throw when their result is a value type, and return null for a reference type.

Filters that keep no element make the call throw, so a null test on the result never runs. Call `FirstOrDefault`, or convert each element to its nullable type before the call.

Calls stay silent after a test of the same sequence, and inside a `try` block with a handler.

## [01]-[REPORTS]

```csharp
static double? Nearest(double[] stops, double at) => stops.Where(stop => stop > at).MinBy(stop => stop - at) is { } found ? found : null;
```

```csharp
static string Named(string[] names) => names.First(static name => name.Length > 3) ?? "none";
```

## [02]-[KEEPS]

```csharp
static double? Nearest(double[] stops, double at) => stops.Where(stop => stop > at).Select(static stop => (double?)stop).MinBy(stop => stop - at);
```

```csharp
static string Named(string[] names) => names.FirstOrDefault(static name => name.Length > 3) ?? "none";
```
