# [TRZ2050]

Use `Curve.DoDirectionsMatch` to tell whether curves run the same way. Closed curves start and end at one point, so the matched and crossed sums of their endpoint distances are equal and the comparison ignores direction. `DoDirectionsMatch` also compares closed curves.

Comparing the distances from one end of a curve finds the nearer end of another, which the rule leaves alone.

## [01]-[REPORTS]

```csharp
bool aligned = first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd)
    < first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart);
```

## [02]-[KEEPS]

```csharp
bool aligned = Curve.DoDirectionsMatch(first, second);
bool startsCloser = end.DistanceTo(next.PointAtStart) < end.DistanceTo(next.PointAtEnd);
```
