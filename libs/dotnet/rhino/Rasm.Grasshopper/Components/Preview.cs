using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Widgets;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union Preview(Widget, Seq<ModelPart>, Func<RhinoDoc, IO<Unit>>, Action<DisplayBag, CancellationToken>);

public sealed record Previewed<T>(T Value, Preview Preview) where T : notnull;

internal sealed record IterationPreview(int Index, Preview Preview, MetaData Meta, Option<Guid> Output, Option<NodaTime.Duration> Playback);
