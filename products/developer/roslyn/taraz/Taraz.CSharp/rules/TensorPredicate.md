# [TRZ3032]

Numeric predicate restated over a contiguous buffer, call its `TensorPrimitives` test over the span.

Scalar predicates must implement the corresponding `INumberBase` member. `All` replacements must succeed for empty input, even when the tensor operation alone returns false.

## [01]-[REPORTS]

```csharp
bool containsNaN = samples.ToArray().Any(float.IsNaN);
```

## [02]-[KEEPS]

```csharp
bool finite = readings.Select(Measured).All(double.IsFinite);
```
