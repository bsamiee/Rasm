# [TRZ2037]

`Matrix.BackSolve` and `BackSolvePoints` use a nonnegative zero tolerance to check the residual entries. Supply a nonnegative value. A tolerance chosen for a specific operation is valid even when a document also has a tolerance.

## [01]-[REPORTS]

```csharp
static double[]? Solve(Matrix matrix, double[] rhs) => matrix.BackSolve(-0.01, rhs);
```

## [02]-[KEEPS]

```csharp
static double[]? Solve(Matrix matrix, double[] rhs) => matrix.BackSolve(0.01, rhs);
```
