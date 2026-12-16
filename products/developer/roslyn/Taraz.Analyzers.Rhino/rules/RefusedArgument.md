# [TRZ2045]

Argument the SDK refuses or reads as another meaning, pass one it accepts.

## [01]-[REPORTS]

```csharp
internal static bool Gaussian(Mesh mesh) => mesh.ComputeCurvatureApproximation(0, out double[] _);
```

## [02]-[KEEPS]

```csharp
internal static bool Gaussian(Mesh mesh) => mesh.ComputeCurvatureApproximation(1, out double[] _);
```
