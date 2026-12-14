# [TRZ3032]

Apply the matching `TensorPrimitives` predicate to the numeric span. A built-in predicate over a temporary array or an eagerly constructed sequence needs neither the temporary collection nor a LINQ delegate. Keep the scalar conversion when the validation tests the converted value.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `TensorPredicate`                |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `TensorPredicateRule`            |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[QUANTIFIER]

```csharp
bool containsNaN = samples.ToArray().Any(float.IsNaN);
bool fits = Seq(first, second).ForAll(static value => float.IsFinite((float)value));
```

## [03]-[SPAN_PREDICATE]

```csharp
bool containsNaN = TensorPrimitives.IsNaNAny(samples);
bool fits = TensorPrimitives.IsFiniteAll([(float)first, (float)second]);
```

`All` and `ForAll` accept an empty source. For a span that can be empty, preserve that case with `samples.IsEmpty || TensorPrimitives.IsFiniteAll(samples)`.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Call `TensorPrimitives.{0}` over the numeric span{1}
```
