# [TRZ2051]

Value built for one use, hold it across calls.

`Region.ContainsFast` builds a lookup table on its first call and keeps it in that region. A region tested once pays for the table and drops it, where `Region.Contains` tests one point without it and returns a `RegionRelation`. Regions read through a field, a parameter, a loop, or a lambda stay, as more points can follow.

`PostProcessFrameBuffer` runs once per frame, and RhinoCommon documents one array reused across frames for `TryCopyFrameBuffer`. Reports cover arrays copied into and passed to `VideoWriter.AddFrame` in one callback, as a recording takes many frames. Arrays handed to any other code stay, as it can keep them or capture one frame.

## [01]-[REPORTS]

```csharp
bool inside = Region.CreateFromCurves(outer).ContainsFast(point);

protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) {
    byte[] pixels = new byte[_stride * _writer.Height];
    if (e.TryCopyFrameBuffer(pixels, _stride)) _writer.AddFrame(pixels, _stride);
}
```

## [02]-[KEEPS]

```csharp
bool inside = Region.CreateFromCurves(outer).Contains(point) == RegionRelation.Inside;

Region region = Region.CreateFromCurves(outer);
int count = points.Count(point => region.ContainsFast(point));

protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) {
    if (e.TryCopyFrameBuffer(_pixels, _stride)) _writer.AddFrame(_pixels, _stride);
}
```
