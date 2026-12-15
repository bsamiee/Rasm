using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Types;
using Grasshopper2.UI.Icon;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasObjectDefinition<TState>(Guid Id, TState Initial, Func<CanvasObjectScope<TState>, Body> Content) : ObjectDefinition(Id) where TState : notnull {
    internal override Fin<Type> Host(Type marker)
        => Try.lift(() => typeof(CanvasObjectHost<,>).MakeGenericType(marker, typeof(TState))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Mismatched, (marker, typeof(TState)), inner: error));
}

public sealed class CanvasObjectScope<TState> where TState : notnull {
    private const string Element = "Value";

    private readonly Name _key;
    private readonly Preference<TState> _stored;
    private readonly TState _initial;
    private readonly Atom<Option<(Guid Gesture, Applied Applied)>> _last = Atom(Option<(Guid Gesture, Applied Applied)>.None);

    internal CanvasObjectScope(IDocumentObject owner, Name key, Preference<TState> stored, TState initial) => (Owner, _key, _stored, _initial) = (owner, key, stored, initial);

    public IDocumentObject Owner { get; }

    public TState State => Session.Run(_stored.Read).IfFail(_initial);

    public IO<Unit> Update(VerbNoun name, Func<TState, TState> change, Guid gesture = default)
        => from current in _stored.Read
           let next = change(current)
           from written in Optional(Owner.Document).Match(
               Some: document =>
                   from prior in IO.lift(() => _last.Value.Filter(held => gesture != Guid.Empty && held.Gesture == gesture))
                   from merged in prior.Traverse(held => IO.lift(() => document.Undo.Undo()).Bind(_ => held.Applied.Withdraw)).As()
                   from applied in DocumentEdit.Apply(document, name, new DocumentEdit.Change(
                       new ObjectQuery.Ids(Owner.InstanceId),
                       new ObjectChange.Stored(_key.ToString(), values => values.Set(_key.ToString(), new NTuple((Element, Garden.Pear(next)))))))
                   from kept in IO.lift(() => _last.Swap(_ => Some((gesture, applied))))
                   select unit,
               None: () => _stored.Write(next))
           select unit;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CanvasObjectHost<TMarker, TState> : DocumentObject, ICustomIoId, IStateHost<TState>
    where TMarker : IDefined<ObjectDefinition> where TState : notnull {

    // --- [STATE]

    private static readonly CanvasObjectDefinition<TState> s_definition = (CanvasObjectDefinition<TState>)TMarker.Definition;
    private static readonly Name s_key = new(nameof(IStateHost<TState>.State));

    public CanvasObjectHost() : base(s_definition.Named(typeof(TMarker))) => s_definition.Attach(this);

    public CanvasObjectHost(IReader reader) : base(reader) => s_definition.Attach(this);

    public Guid CustomIoId => s_definition.Id;

    StateSource<TState> IStateHost<TState>.State => Stored.State;

    private Preference<TState> Stored => ObjectValue.Of(this, s_key, s_definition.Initial, Nomen);

    // --- [HOST]

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TMarker), () => base.IconInternal);

    public override Phase Phase => Phase.Irrelevant;

    public override ObjectSolutionState State => ObjectSolutionState.Irrelevant;

    public override IObjectConnectivity Connectivity => new ObjectConnectivity(InstanceId);

    public override void Expire() { }

    public override SolutionData Compute(Solution solution, CallStack stack) => SolutionData.Empty(solution.Id);

    protected override IAttributes CreateAttributes() => new BodyAttributes(this, s_definition.Content(new CanvasObjectScope<TState>(this, s_key, Stored, s_definition.Initial)));
}
