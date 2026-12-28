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

internal sealed record SynchronizedValue<T>(DocumentData<T> Rhino, StoredValueKey<T> Grasshopper)
    where T : notnull, IEquatable<T> {
    private sealed class Updates(SynchronizedValue<T> held, RhinoDoc rhino, Document graph) {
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
                    ? held.WriteRhino(rhino, value, this) >> held.WriteGrasshopper(graph, value, this) : unitIO)
                .Ensuring(atomicIO(() => _state.Swap(static state => state with { Pending = state.Open ? state.Pending.Tail : [] }))
                    .Bind(next => next.Pending.Head.Match(Some: Apply, None: static () => unitIO)));
    }

    public IO<Unit> ToGrasshopper(RhinoDoc rhino, Document grasshopper)
        => ReadRhino(rhino).Bind(value => WriteGrasshopper(grasshopper, value));

    public IO<Unit> ToRhino(RhinoDoc rhino, Document grasshopper)
        => ReadGrasshopper(grasshopper, value => WriteRhino(rhino, value));

    private IO<Unit> WriteGrasshopper(Document grasshopper, T value, Updates? changes = null)
        => grasshopper.Read(Grasshopper).Bind(current =>
            current.Present.Exists(held => held.Equals(value)) ? unitIO
                : Writing(changes, grasshopper, grasshopper.Write(Grasshopper, value)));

    private IO<Unit> WriteRhino(RhinoDoc rhino, T value, Updates? changes = null)
        => ReadRhino(rhino).Bind(held => held.Equals(value) ? unitIO
            : Rhino.Writable(rhino) >> Writing(changes, rhino, Rhino.Restore(rhino, value)));

    private static IO<Unit> Writing(Updates? changes, object source, IO<Unit> write)
        => changes is null ? write : changes.Writing(source, write);

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper, Option<HostEvent<Unit>> rhinoChanged = default)
        => IO.lift(static () => Ref(Option<Owned<Unit>>.None)).Bind(slot => Scopes.Replace(slot,
            from changes in Scopes.Acquired(IO.lift(() => new Updates(this, rhino, grasshopper)), static updates => updates.Close)
            let closing = DocumentEvents.Closing.In(rhino).Signal() + HostEvent.Of<DocumentStateEventArgs>(
                handler => grasshopper.StateChanged += handler, handler => grasshopper.StateChanged -= handler)
                .Choose(static args => Conversions.Present(args.NewState is DocumentState.Closing or DocumentState.Closed, unit))
            from detached in closing.Within(_ => changes.Close >> Scopes.Clear(slot))
            from push in rhinoChanged.IfNone(() => DocumentEvents.Opened.In(rhino).Signal() + DocumentEvents.PropertiesChanged.In(rhino).Signal() + DocumentEvents.UndoRedone.In(rhino).Signal())
                .Within(_ => ReadRhino(rhino).Bind(value => changes.Queue(rhino, value)))
            from pull in grasshopper.Changed(Grasshopper).Within(_ => ReadGrasshopper(grasshopper, value => changes.Queue(grasshopper, value)))
            select unit)).OnMainThread;

    private IO<T> ReadRhino(RhinoDoc rhino)
        => use(static () => new FileWriteOptions()).Bind(options => Rhino.Held(rhino, options)).Bracket().OnMainThread;

    private IO<Unit> ReadGrasshopper(Document grasshopper, Func<T, IO<Unit>> react)
        => grasshopper.Read(Grasshopper).Bind(stored => stored.Present.Match(Some: react, None: static () => unitIO));
}
