# [TRZ2020]

Host state opened and left open, close it on every path.

## [01]-[REPORTS]

```csharp
static void Draw(DisplayPipeline display, Transform frame, Mesh mesh, bool hidden) {
    display.PushModelTransform(frame);
    if (hidden) return;
    display.DrawMeshWires(mesh, Color.Black);
    display.PopModelTransform();
}
```

## [02]-[KEEPS]

```csharp
static void Draw(DisplayPipeline display, Transform frame, Mesh mesh, bool hidden) {
    display.PushModelTransform(frame);
    try {
        if (hidden) return;
        display.DrawMeshWires(mesh, Color.Black);
    } finally {
        display.PopModelTransform();
    }
}

static Action<DisplayPipeline, Action> Tested(bool enabled)
    => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting());
```
