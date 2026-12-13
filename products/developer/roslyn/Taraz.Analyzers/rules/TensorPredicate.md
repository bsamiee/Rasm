# [TRZ3032]

Apply the matching `TensorPrimitives` predicate to the numeric span. A built-in predicate over a temporary array or an eagerly constructed sequence needs neither the temporary collection nor a LINQ delegate. Keep the scalar conversion when the validation tests the converted value.

## [01]-[QUANTIFIER]

```csharp
bool containsNaN = samples.ToArray().Any(float.IsNaN);
bool fits = Seq(first, second).ForAll(static value => float.IsFinite((float)value));
```

## [02]-[SPAN_PREDICATE]

```csharp
bool containsNaN = TensorPrimitives.IsNaNAny(samples);
bool fits = TensorPrimitives.IsFiniteAll([(float)first, (float)second]);
```

`All` and `ForAll` accept an empty source. For a span that can be empty, preserve that case with `samples.IsEmpty || TensorPrimitives.IsFiniteAll(samples)`.
