# [TRZ2037]

Literal tolerance beside a document, read the tolerance in reach.

## [01]-[REPORTS]

```csharp
static Curve[] Joined(RhinoDoc doc, Curve[] segments) => Curve.JoinCurves(segments, 0.01);
```

## [02]-[KEEPS]

```csharp
static Curve[] Joined(RhinoDoc doc, Curve[] segments) => Curve.JoinCurves(segments, doc.ModelAbsoluteTolerance);
```
