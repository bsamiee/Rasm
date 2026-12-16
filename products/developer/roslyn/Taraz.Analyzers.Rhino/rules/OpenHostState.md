# [TRZ2020]

Pair each display stack push, render change, archive chunk, log indent and undo record with the corresponding close on the same receiver. Pass the serial from a successful `BeginUndoRecord` back to the document that issued it. A zero serial means Rhino opened no record.

Restore redraw, undo recording and Grasshopper solution switches to their earlier values. Capture the value before disabling the switch. Use `finally` when intermediate work can throw. Archive chunks and log indents require a close on explicit exits, since an exception during writing can abandon the stream.

Rhino resets color fade, dither transparency and diagonal hatch effects between objects and frames. Setting one of those effects for an object creates no cleanup obligation.

## [01]-[REPORTS]

```csharp
static void Draw(DisplayPipeline display, Transform frame, Mesh mesh) {
    display.PushModelTransform(frame);
    display.DrawMeshWires(mesh, Color.Black);
    display.PopModelTransform();
}

static void Edit(RhinoDoc doc, RhinoDoc other) {
    uint serial = doc.BeginUndoRecord("Move");
    if (serial != 0) other.EndUndoRecord(serial);
}
```

A draw can throw before the pop. A different document cannot close the record even if the same serial occurs there.

## [02]-[KEEPS]

```csharp
static void Draw(DisplayPipeline display, Transform frame, Mesh mesh) {
    display.PushModelTransform(frame);
    try {
        display.DrawMeshWires(mesh, Color.Black);
    } finally {
        display.PopModelTransform();
    }
}

static void Fade(DrawObjectEventArgs draw)
    => draw.Display.DisplayPipelineAttributes.SetDitherTransparencyEffect(0.5f);
```

A conduit can push on its event pipeline in `PreDrawObjects` and pop in `PostDrawObjects`. For LanguageExt effects, register the release at acquisition with `use` and enclose the work in a bracket. A later step in a `>>` sequence may never run.
