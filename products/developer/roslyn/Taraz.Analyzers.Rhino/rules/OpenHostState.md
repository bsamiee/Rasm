# [TRZ2020]

Host state opened and left open, close it on every path.

Every way out of the member counts, an exception a call raises between the open and the close included, as a pipeline, a render content change, an undo record, and a redraw or solution switch stay open for the host after the raise. A chunk of a `BinaryArchiveWriter` or `BinaryArchiveReader` and an indent of a `TextLog` count the written exits alone, as a raise abandons the archive or log they shape.

## [01]-[REPORTS]

```csharp
static void Draw(DisplayPipeline display, Transform frame, Mesh mesh, bool hidden) {
    display.PushModelTransform(frame);
    if (hidden) return;
    display.DrawMeshWires(mesh, Color.Black);
    display.PopModelTransform();
}

static void Drawn(DisplayPipeline display, Transform frame, Mesh mesh) {
    display.PushModelTransform(frame);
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

static void Written(BinaryArchiveWriter writer, uint code) {
    writer.BeginWrite3dmChunk(code, 1, 0);
    writer.WriteInt(0);
    writer.EndWrite3dmChunk();
}

static Action<DisplayPipeline, Action> Tested(bool enabled)
    => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting());
```
