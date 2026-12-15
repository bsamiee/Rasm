# [TRZ3032]

Numeric predicate restated over a contiguous buffer, call its `TensorPrimitives` test over the span.

## [01]-[REPORTS]

```csharp
bool containsNaN = samples.ToArray().Any(float.IsNaN);
```

## [02]-[KEEPS]

```csharp
bool finite = readings.Select(Measured).All(double.IsFinite);
```
