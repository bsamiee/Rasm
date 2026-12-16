# [TRZ2045]

Supply a value inside the SDK member's contract. The diagnostic gives the member's response to the refused value. The bound parameter identifies the contract even when a caller names or reorders its arguments.

In a contract row, `|` joins alternatives and `&` joins conditions that must hold together.

## [01]-[REPORTS]

```csharp
internal static bool Gaussian(Mesh mesh) => mesh.ComputeCurvatureApproximation(0, out double[] _);
```

## [02]-[KEEPS]

```csharp
internal static bool Gaussian(Mesh mesh) => mesh.ComputeCurvatureApproximation(1, out double[] _);
```
