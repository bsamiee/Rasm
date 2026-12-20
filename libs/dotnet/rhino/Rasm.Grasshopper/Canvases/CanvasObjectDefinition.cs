using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasObjectDefinition<TState>(Guid Id, TState Initial, Func<CanvasObjectScope<TState>, Body> Content) : ObjectDefinition(Id) where TState : notnull {
    public CanvasObjectDefinition(Guid id, TState initial, Interface<TState> controls, TimeProvider clock)
        : this(id, initial, _ => InterfaceBody.Of(clock, controls)) { }

    internal override (int Inputs, int Outputs) Sides => (0, 0);

    internal override Fin<ObjectFactory> Host<TMarker>() => Factory<CanvasObjectHost<TMarker, TState>>();
}

public sealed class CanvasObjectScope<TState> where TState : notnull {
    private static readonly Name s_key = new(nameof(IStateHost.State));

    internal CanvasObjectScope(IDocumentObject owner, TState initial) {
        Owner = owner;
        State = ObjectValue.Of(owner, s_key, initial, owner.Nomen);
        Source = State.State with {
            Write = commit => Updated((commit.Name, Owner.Nomen.Name), commit.Change, None),
            Atomic = true,
        };
    }

    public IDocumentObject Owner { get; }
    public Preference<TState> State { get; }
    public StateSource<TState> Source { get; }

    public IO<Unit> Update(VerbNoun name, Func<TState, TState> change, Option<Guid> gesture = default)
        => Updated(name, prior => change(prior), gesture);

    public IO<Unit> Edit(Canvas canvas, RectangleF frame)
        => (from current in State.Read
            from edited in CanvasView.Edit(canvas, frame, Owner, current, next =>
                Seq<DocumentEdit>(ObjectValue.Storing(s_key, next).At(Owner)))
            select unit).OnMainThread;

    private IO<Unit> Updated(VerbNoun name, Func<TState, Fin<TState>> change, Option<Guid> gesture) {
        IO<Option<ObjectChange.Stored>> plan =
            from prior in State.Read
            from next in LanguageExt.IO.lift(() => change(prior))
            select Conversions.Present(!Conversions.Same(prior, next), next).Map(value => ObjectValue.Storing(s_key, value, gesture));
        return LanguageExt.IO.lift(() => Owner.Document is { } document
            ? DocumentEdit.Apply(document, name,
                from attached in LanguageExt.IO.lift(() => DocumentEdit.Member(document, Owner))
                from stored in plan
                select stored.Map(edit => (DocumentEdit)edit.At(Owner)).ToSeq()).Map(unit)
            : plan.Bind(stored => stored.Traverse(edit => edit.Commit(Owner, name)).As()).Map(unit)).Flatten().OnMainThread;
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CanvasObjectHost<TMarker, TState> : DocumentObject, ICustomIoId, IStateHost
    where TMarker : IDefined<ObjectDefinition> where TState : notnull {

    // --- [STATE]

    private static readonly CanvasObjectDefinition<TState> s_definition =
        Conversions.Cast<CanvasObjectDefinition<TState>>(ObjectDeclaration<TMarker>.Definition, typeof(TMarker)).ThrowIfFail();
    private ObjectConnectivity? _connectivity;

    public CanvasObjectHost() : base(s_definition.Named(typeof(TMarker))) => s_definition.Attach(this);

    public CanvasObjectHost(IReader reader) : base(reader) => s_definition.Attach(this);

    public Guid CustomIoId => s_definition.Id;

    Fin<StateSource<T>> IStateHost.State<T>() => Conversions.Cast<StateSource<T>>(Scope.Source, typeof(T));

    public CanvasObjectScope<TState> Scope => field ??= new(this, s_definition.Initial);

    // --- [HOST]

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TMarker), () => base.IconInternal);

    public override Grasshopper2.Doc.Phase Phase => Grasshopper2.Doc.Phase.Irrelevant;

    public override ObjectSolutionState State => ObjectSolutionState.Irrelevant;

    public override IObjectConnectivity Connectivity => _connectivity is { Owner: var id } connected && id == InstanceId
        ? connected : _connectivity = new ObjectConnectivity(InstanceId);

    public override void Expire() { }

    public override SolutionData Compute(Solution solution, CallStack stack) => SolutionData.Empty(solution.Id);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        using IDisposable category = panel.BeginCategory(Nomen.Name);
        _ = s_definition.Panelled(this, panel, []);
    }

    protected override IAttributes CreateAttributes() {
        Body content = s_definition.Content(Scope);
        return new BodyAttributes(new Anchor(this), s_definition.Body.Fold(content, static (body, extra) => body.Then(extra)));
    }

    // --- [ATTRIBUTES]

    private sealed class Anchor(IDocumentObject owner) : Attributes<IDocumentObject>(owner) {
        public override void InvalidateLayout() { }

        public override void Layout(Shape shape) => Bounds = new RectangleF(Pivot, SizeF.Empty);

        public override void Draw(Context context, Skin skin) { }
    }
}
