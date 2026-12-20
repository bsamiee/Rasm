using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Widgets;

public sealed record ShownWidget(IO<BoundingBox> Bounds, WidgetNeeds Unserved) {
    internal Atom<HashMap<uint, CameraSample>> Pictures { get; init; } = Atom(HashMap<uint, CameraSample>());
    internal rhino_handle Handle { get; init; }
    public IO<HashMap<Key, Point3d>> Targets { get; init; } = IO.pure(HashMap<Key, Point3d>());
    internal Func<DisplayPipeline, IO<Unit>> Painted { get; init; } = static _ => unitIO;
    internal Func<RhinoDoc, RhinoViewport, System.Drawing.Point, IO<Unit>> Pressed { get; init; } = static (_, _, _) => unitIO;
    internal IO<Widget> Defined { get; init; } = IO.pure(Widget.Empty);
    internal IO<Unit> Refreshed { get; init; } = unitIO;
    internal Func<bool> IsAdopting { get; init; } = static () => false;
    internal Func<IO<Unit>, IO<Unit>> Together { get; init; } = static edits => edits;
    internal Option<EditSamples> Edits { get; init; }

    // --- [DRAWING]

    public bool IsPresented => !IsAdopting();

    public IO<Unit> Refresh() => Refreshed;

    public unsafe IO<Unit> Draw(DisplayPipeline pipeline)
        => Native.Available && Handle.pool is not 0u
            ? Native.Call<Unit>(pipeline.Viewport.Id, (session, _) => HostNative.rhino_display_list_draw(session, Handle, (void*)Interop.NativeNonConstPointer(pipeline)))
            : Painted(pipeline);

    // --- [SESSIONS]

    public static unsafe IO<Unit> Focus(RhinoDoc doc)
        => Native.Available
            ? Native.Call<Unit>(doc.RuntimeSerialNumber, (session, _) => HostNative.rhino_host_focus(session, doc.RuntimeSerialNumber))
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, nameof(Focus)));

    public static unsafe IO<Seq<ShownWidget>> Of(RhinoDoc doc, Guid associated)
        => Native.Available
            ? from read in atomIO<Fin<Seq<rhino_handle>>>(Fault.Of(RhinoReason.Missing, nameof(Of)))
              from called in Native.Call<Unit>(associated, (session, _) => Delivered(read, session, new rhino_object { document = doc.RuntimeSerialNumber, id = associated }))
              from handles in IO.lift(read.Value)
              select handles.Map(handle => new ShownWidget(
                  Native.Call<BoundingBox>(handle, (session, bounds) => HostNative.rhino_display_list_bounds_read(session, handle, bounds)), WidgetNeeds.None) {
                  Handle = handle,
              })
            : IO.fail<Seq<ShownWidget>>(Fault.Of(RhinoReason.Unavailable, nameof(Of)));

    private static unsafe rhino_status Delivered(Atom<Fin<Seq<rhino_handle>>> read, rhino_session* session, rhino_object owner) {
        Fin<Seq<rhino_handle>> rows = Native.Rows<rhino_handle, rhino_handle>(
            owner.id, static handle => handle, filled => HostNative.rhino_host_widgets_read(session, owner, *filled));
        return read.Swap(_ => rows).Match(Succ: static _ => rhino_status.done, Fail: static _ => rhino_status.declined);
    }
}
