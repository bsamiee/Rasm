using System.Runtime.Versioning;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.UI.Rows;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetSheet Sheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetSheet.Empty);

    public Seq<int> Locked { get; init; }
}

public sealed record WidgetBinding<T>(IO<T> Read, Func<Edit<T>, IO<Unit>> Edited) where T : notnull {
    public Option<HostEvent<Unit>> Changed { get; init; }
    public Option<Func<T, Transform, Fin<T>>> Transformed { get; init; }
    public bool Follows { get; init; }
    public IO<WidgetPresence> Presence { get; init; } = IO.pure(WidgetPresence.Shown);

    public static WidgetBinding<T> Of(Preference<T> held) =>
        new(held.Read, edit => edit.Applied.Traverse(held.Write).As().Map(static _ => unit)) { Changed = Some(held.Signal) };
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WidgetHost {
    public sealed record Overlay : WidgetHost {
        public Option<RhinoDoc> Document { get; init; }
        public Option<Guid> Viewport { get; init; }
        public Option<Guid> Owner { get; init; }
    }

    public sealed record Resident(RhinoDoc Document, string Singular, string Plural) : WidgetHost {
        public Seq<Guid> Associated { get; init; }
        public bool Follows { get; init; }
        public Option<Parameter<Plane>> Frame { get; init; }
    }

    public sealed record Phantom(RhinoDoc Document, string Singular, string Plural) : WidgetHost {
        public Seq<Guid> Associated { get; init; }
        public bool Follows { get; init; }
    }
}

public sealed record ShownWidget(IO<BoundingBox> Bounds) {
    internal RasmRhinoHandle Handle { get; init; }

    [SupportedOSPlatform("macos27.0")]
    public unsafe IO<Unit> Draw(DisplayPipeline pipeline) =>
        Native.Call<Unit>(this, (session, _) => NativeMethods.rasm_rhino_display_list_draw(session, Handle, (void*)Interop.NativeNonConstPointer(pipeline)));
}
