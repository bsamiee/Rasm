using Grasshopper2.Doc;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SynchronizedFrame<T>(ArchiveFrame<T> RhinoFrame, DocumentValueKey<T> GrasshopperKey)
    where T : notnull, IEquatable<T> {
    private sealed class Updates(SynchronizedFrame<T> frame, RhinoDoc rhino, Document graph) {
        private readonly Ref<(Seq<T> Pending, object? Writing, bool Open)> _state = Ref<(Seq<T> Pending, object? Writing, bool Open)>(([], null, true));

        internal IO<Unit> Close => _state.Exchange(static state => state with { Open = false }).Map(unit);

        internal IO<Unit> Writing(object source, IO<Unit> write)
            => _state.Exchange(state => state with { Writing = source })
                .Bind(state => state.Open ? write : unitIO)
                .Ensuring(_state.Exchange(static state => state with { Writing = null }));

        internal IO<Unit> Queue(object source, T value)
            => _state.Exchange(state => !state.Open || state.Pending.Last.Exists(value.Equals)
                    || (ReferenceEquals(source, state.Writing) && state.Pending.Head.Exists(value.Equals))
                ? state : state with { Pending = state.Pending.Add(value) })
                .Bind(prior => prior.Open && prior.Pending.IsEmpty ? Apply(value) : unitIO).Uninterrupted;

        private IO<Unit> Apply(T value)
            => _state.ValueIO.Bind(state => state.Open && graph.State is not (DocumentState.Closing or DocumentState.Closed)
                    ? frame.WriteRhino(rhino, value, this) >> frame.WriteGrasshopper(graph, value, this) : unitIO)
                .Ensuring(atomicIO(() => _state.Swap(static state => state with { Pending = state.Open ? state.Pending.Tail : [] }))
                    .Bind(next => next.Pending.Head.Match(Some: Apply, None: static () => unitIO)));
    }

    public IO<Unit> PushToGrasshopper(RhinoDoc rhino, Document grasshopper)
        => ReadRhino(rhino).Bind(value => WriteGrasshopper(grasshopper, value));

    public IO<Unit> PullFromGrasshopper(RhinoDoc rhino, Document grasshopper)
        => ReadGrasshopper(grasshopper, value => WriteRhino(rhino, value));

    private IO<Unit> WriteGrasshopper(Document grasshopper, T value, Updates? changes = null)
        => DocumentValues.Read(grasshopper, GrasshopperKey).Bind(current =>
            current.Exists(held => held.Equals(value)) ? unitIO
                : Writing(changes, grasshopper, DocumentValues.Write(grasshopper, GrasshopperKey, value)));

    private IO<Unit> WriteRhino(RhinoDoc rhino, T value, Updates? changes = null)
        => ReadRhino(rhino).Bind(held => held.Equals(value) ? unitIO
            : RhinoFrame.Writable(rhino) >> Writing(changes, rhino, RhinoFrame.Restore(rhino, value)));

    private static IO<Unit> Writing(Updates? changes, object source, IO<Unit> write)
        => changes is null ? write : changes.Writing(source, write);

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper)
        => Follow(
            rhino,
            grasshopper,
            DocumentEvents.Opened.WithHeadless().In(rhino).Signal()
                + DocumentEvents.PropertiesChanged.In(rhino).Signal()
                + DocumentEvents.UndoRedone.In(rhino).Signal());

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper, HostEvent<Unit> rhinoChanged)
        => IO.lift(static () => Ref(Option<Owned<Unit>>.None)).Bind(slot => Scopes.Replace(slot,
            from changes in Scopes.Acquired(IO.lift(() => new Updates(this, rhino, grasshopper)), static updates => updates.Close)
            let closing = DocumentEvents.Closing.WithHeadless().In(rhino).Signal() + HostEvent.Of<DocumentStateEventArgs>(
                handler => grasshopper.StateChanged += handler, handler => grasshopper.StateChanged -= handler)
                .Choose(static args => Conversions.Present(args.NewState is DocumentState.Closing or DocumentState.Closed, unit))
            from detached in closing.Within(_ => changes.Close >> Scopes.Clear(slot))
            from push in rhinoChanged.Within(_ => ReadRhino(rhino).Bind(value => changes.Queue(rhino, value)))
            from pull in DocumentValues.Changed(grasshopper, GrasshopperKey).Within(_ => ReadGrasshopper(grasshopper, value => changes.Queue(grasshopper, value)))
            select unit)).OnMainThread;

    private IO<T> ReadRhino(RhinoDoc rhino)
        => use(static () => new FileWriteOptions()).Bind(options => RhinoFrame.Held(rhino, options)).Bracket().OnMainThread;

    private IO<Unit> ReadGrasshopper(Document grasshopper, Func<T, IO<Unit>> react)
        => DocumentValues.Read(grasshopper, GrasshopperKey).Bind(stored => stored.Match(Some: react, None: static () => unitIO));
}
