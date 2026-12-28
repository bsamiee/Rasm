using Rasm.Editing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class WidgetPresentation {
    private readonly Func<Guid, IO<Option<bool>>> _inViewport;
    private readonly IO<bool> _interrupt;
    private readonly Func<bool>? _held;

    internal WidgetPresentation(Func<Guid, IO<Option<bool>>> inViewport, IO<bool>? interrupt = null, Func<bool>? held = null)
        => (_inViewport, _interrupt, _held) = (inViewport, interrupt ?? IO.pure(value: false), held);

    public bool IsHeld => _held?.Invoke() is true;

    public IO<Option<bool>> PresentationIn(Guid viewport) => _inViewport(viewport);

    public IO<bool> Interrupt() => _interrupt;
}

public sealed record ShownWidget(IO<BoundingBox> Bounds, WidgetNeeds Unserved) {
    private static readonly WidgetPresentation s_absent = new(static _ => IO.pure(Option<bool>.None));

    internal Ref<HashMap<uint, CameraSample>> Pictures { get; init; } = Ref(HashMap<uint, CameraSample>());
    private Func<rhino_handle> LiveHandle { get; init; } = static () => default;
    internal rhino_handle Handle => LiveHandle();
    public Figure Content
        => new Figure.Custom(() => Session.Run(Bounds).IfFail(BoundingBox.Empty), pipeline => ignore(Session.Run(Draw(pipeline)))) { List = LiveHandle };
    public StateReading<Option<Key>> Pointed { get; init; } = new(IO.pure(Option<Key>.None), HostEvent.Empty<Unit>().Feed);
    public IO<HashMap<Key, Point3d>> Targets { get; init; } = IO.pure(HashMap<Key, Point3d>());
    internal Func<DisplayPipeline, IO<Unit>> Painted { get; init; } = static _ => unitIO;
    internal Func<RhinoDoc, RhinoViewport, System.Drawing.Point, IO<Unit>> Pressed { get; init; } = static (_, _, _) => unitIO;
    internal IO<Widget> Defined { get; init; } = IO.pure(Widget.Empty);
    internal IO<WidgetPresentation> Presented { get; init; } = IO.pure(s_absent);
    internal IO<WidgetPresentation> Refreshed { get; init; } = IO.pure(s_absent);
    internal Func<bool> IsAdopting { get; init; } = static () => false;
    internal Func<IO<Unit>, IO<Unit>> Together { get; init; } = static edits => edits;
    internal Option<EditSamples> Edits { get; init; }
    internal Func<Guid, IO<Option<BoundingBox>>> ViewBounds { get; init; } = static _ => IO.pure(Option<BoundingBox>.None);
    internal Func<Guid, IO<bool>> ViewInput { get; init; } = static _ => IO.pure(value: false);
    internal IO<WidgetNeeds>? CurrentNeeds { get; init; }

    // --- [PRESENTATION]

    public bool IsPresented => !IsAdopting();

    public IO<Option<BoundingBox>> BoundsIn(Guid viewport) => ViewBounds(viewport);

    public IO<WidgetPresentation> Presentation => Presented;

    public IO<Option<bool>> PresentationIn(Guid viewport) => Presentation.Bind(held => held.PresentationIn(viewport));

    public IO<bool> AcceptsInputIn(Guid viewport) => ViewInput(viewport);

    public IO<WidgetNeeds> UnservedNow => CurrentNeeds ?? IO.pure(Unserved);

    public IO<WidgetPresentation> Refresh() => Refreshed;

    public unsafe IO<Unit> Draw(DisplayPipeline pipeline)
        => OnList<Unit>(pipeline, LiveHandle, list => (session, _) => HostNative.rhino_display_list_draw(session, list, (CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline)))
            .Bind(drawn => drawn.IsSome ? unitIO : Painted(pipeline));

    // --- [SESSIONS]

    public static HostEvent<bool> Holding(RhinoDoc doc) => Holds.In(doc);

    public static unsafe IO<Unit> Focus(RhinoDoc doc)
        => Native.Call<Unit>(doc.RuntimeSerialNumber, (session, _) => HostNative.rhino_host_focus(session, doc.RuntimeSerialNumber));

    public static unsafe IO<Seq<ShownWidget>> Of(RhinoDoc doc, Guid associated)
        => from read in atomIO<Fin<Seq<rhino_handle>>>(Fault.Of(RhinoReason.Missing, nameof(Of)))
           let owner = new rhino_object { document = doc.RuntimeSerialNumber, id = associated }
           from called in Native.Call<Unit>(associated, (session, _) => Delivered(read, session, owner))
           from lists in IO.lift(read.Value)
           select lists.Map(list => Of(owner.document, () => list));

    internal static unsafe ShownWidget Of(uint document, Func<rhino_handle> handle)
        => new(OnList<BoundingBox>(typeof(ShownWidget), handle, list => (session, bounds) => HostNative.rhino_display_list_bounds_read(session, list, document: 0, Guid.Empty, bounds))
            .Bind(static bounds => IO.lift(bounds.ToFin(Fault.Of(RhinoReason.Missing, typeof(ShownWidget))))), WidgetNeeds.None) {
            LiveHandle = handle,
            ViewBounds = viewport => OnList<BoundingBox>(viewport, () => viewport == Guid.Empty ? default : handle(),
                list => (session, bounds) => HostNative.rhino_display_list_bounds_read(session, list, document, viewport, bounds)),
            ViewInput = viewport => Live(document, viewport, handle),
            Presented = IO.pure(new WidgetPresentation(viewport => Observed(document, viewport, handle).Map(static shown => shown
                .Filter(static facts => facts.flags.HasFlag(rhino_display_presentation_flags.attached))
                .Map(static facts => !facts.flags.HasFlag(rhino_display_presentation_flags.staged))))),
        };

    internal static IO<bool> Live(uint document, Guid viewport, Func<rhino_handle> handle)
        => Observed(document, viewport, handle).Map(static shown => shown.Exists(static facts => facts.flags.HasFlag(rhino_display_presentation_flags.live)));

    internal static unsafe IO<Option<rhino_display_presentation>> Observed(uint document, Guid viewport, Func<rhino_handle> handle)
        => OnList<rhino_display_presentation>(viewport, () => viewport == Guid.Empty ? default : handle(),
            list => (session, facts) => HostNative.rhino_display_list_presentation_read(session, list, document, viewport, facts));

    private static IO<Option<T>> OnList<T>(object subject, Func<rhino_handle> handle, Func<rhino_handle, SessionEntry<T>> entry) where T : unmanaged
        => IO.lift(handle).Bind(list => list.pool is 0u ? IO.pure(Option<T>.None)
            : Native.Call(subject, entry(list)).Map(Some)
                | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Unavailable), static _ => IO.pure(Option<T>.None)));

    private static unsafe rhino_status Delivered(Atom<Fin<Seq<rhino_handle>>> read, rhino_session* session, rhino_object owner) {
        Fin<Seq<rhino_handle>> rows = Native.Rows<rhino_handle, rhino_handle>(owner.id, static handle => handle,
            filled => HostNative.rhino_host_lists_read(session, owner, *filled));
        ignore(read.Swap(_ => rows));
        return rhino_status.done;
    }
}
