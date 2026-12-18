# [TRZ3032]

Numeric predicate restated over a contiguous buffer, call its `TensorPrimitives` test over the span.

Buffers include spans copied to arrays, and arrays or immutable arrays held in a variable. Scalar predicates must implement the corresponding `INumberBase` member. `All` replacements must succeed for empty input, even when the tensor operation alone returns false.

## [01]-[REPORTS]

```csharp
bool containsNaN = samples.ToArray().Any(float.IsNaN);
static bool Finite(double[] values) => values.All(double.IsFinite);
```

## [02]-[KEEPS]

```csharp
bool finite = readings.Select(Measured).All(double.IsFinite);
```
