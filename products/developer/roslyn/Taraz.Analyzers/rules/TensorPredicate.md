# [TRZ3032]

Numeric predicate restated over a contiguous buffer, call its `TensorPrimitives` test over the span.

The scalar predicate must implement the corresponding `INumberBase` member. A replacement of `All` must still succeed for empty input, even when the tensor operation alone would return false.

## [01]-[REPORTS]

```csharp
bool containsNaN = samples.ToArray().Any(float.IsNaN);
```

## [02]-[KEEPS]

```csharp
bool finite = readings.Select(Measured).All(double.IsFinite);
```
