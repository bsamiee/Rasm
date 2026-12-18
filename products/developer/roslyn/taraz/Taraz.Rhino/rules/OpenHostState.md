# [TRZ2020]

Pair each display stack push, dynamic view change, render change, dynamic field edit, archive chunk, log indent, Metal encoder and undo record with the corresponding close on the same receiver. Pass the serial from a successful `BeginUndoRecord` back to the document that issued it. A zero serial means Rhino opened no record. Viewport projection and construction plane pushes stay open: they record the view for Rhino's view and construction plane undo, and the pop is that undo.

Restore redraw, undo recording and Grasshopper solution switches to their earlier values. Capture the value before disabling the switch. Operations that can overlap need a shared count, as each one can capture a value another has already disabled. Use `finally` when intermediate work can throw. Archive chunks and log indents require a close on explicit exits, since an exception during writing can abandon the stream.

Rhino resets color fade, dither transparency and diagonal hatch effects between objects and frames. Setting one of those effects for an object creates no cleanup obligation.

## [01]-[REPORTS]

```csharp
static void Draw(DisplayPipeline display, Transform frame, Mesh mesh) {
    display.PushModelTransform(display.ModelTransform * frame);
    display.DrawMeshWires(mesh, Color.Black);
    display.PopModelTransform();
}

static void Edit(RhinoDoc doc, RhinoDoc other) {
    uint serial = doc.BeginUndoRecord("Move");
    if (serial != 0) other.EndUndoRecord(serial);
}

static IO<Unit> Change(RenderContent content, IO<Unit> work)
    => IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program)) >> work >> IO.lift(content.EndChange);
```

Draws can throw before the pop. Other documents cannot close the record, even under an identical serial.

## [02]-[KEEPS]

```csharp
static void Draw(DisplayPipeline display, Transform frame, Mesh mesh) {
    display.PushModelTransform(display.ModelTransform * frame);
    try {
        display.DrawMeshWires(mesh, Color.Black);
    } finally {
        display.PopModelTransform();
    }
}

static void Fade(DrawObjectEventArgs draw)
    => draw.Display.DisplayPipelineAttributes.SetDitherTransparencyEffect(0.5f);

static IO<Unit> Change(RenderContent content, IO<Unit> work)
    => use(IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(content.EndChange)).Bind(_ => work).Bracket();
```

Conduits can push on their event pipeline in `PreDrawObjects` and pop in `PostDrawObjects`, where every path must reach the pop. In LanguageExt effects, register release at acquisition with `use` and enclose work in a bracket. Failure or cancellation skips later steps of a `>>` sequence. Resources are keyed by value, so a bracket releases `Unit` once however many `use` steps acquire it.
