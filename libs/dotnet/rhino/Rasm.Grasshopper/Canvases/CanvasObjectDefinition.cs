using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Panels;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CanvasObjectDefinition<TState>(Guid Id, TState Initial, Func<CanvasObjectScope<TState>, Body> Content) : ObjectDefinition(Id) where TState : notnull {
    public StoredForm<TState> Storage { get; init; } = StoredForm.Of<TState>();

    public CanvasObjectDefinition(Guid id, TState initial, Interface<TState> controls, TimeProvider clock)
        : this(id, initial, _ => InterfaceBody.Of(clock, controls)) { }

    internal override (int Inputs, int Outputs) Sides => (0, 0);

    internal override Fin<ObjectFactory> Host<TMarker>() => Factory<CanvasObjectHost<TMarker, TState>>();
}

public sealed class CanvasObjectScope<TState> where TState : notnull {
    private readonly StoredValueKey<TState> _key;
    private readonly TState _initial;

    public IDocumentObject Owner { get; }
    public Preference<TState> State { get; }
    public StateSource<TState> Source { get; }

    internal CanvasObjectScope(IDocumentObject owner, CanvasObjectDefinition<TState> definition) {
        _initial = definition.Initial;
        _key = new(nameof(IStateHost.State)) { Form = definition.Storage };
        Owner = owner;
        State = owner.Preference(_key, _initial, owner.Nomen);
        Source = StateSource.Of(State.Read, State.State.Changed,
            commit => owner.Revise(_key, _initial, commit.Change, (commit.Name, owner.Nomen.Name))) with { Atomic = true };
    }

    public IO<Unit> Update(VerbNoun name, Func<TState, TState> change, Guid gesture = default)
        => Owner.Revise(_key, _initial, prior => Fin.Succ(change(prior)), name, gesture);

    public IO<Unit> Edit(Canvas canvas, RectangleF frame)
        => (from current in State.Read
            from edited in canvas.EditInline(Owner, frame, Garden.Pear(current), next => DocumentEdit.SetValue(Owner, _key, next.Item).Map(static edit => Seq(edit)))
            select unit).OnMainThread;
}

internal sealed class CanvasObjectHost<TMarker, TState> : DocumentObject, ICustomIoId, IStateHost
    where TMarker : IDefined<ObjectDefinition> where TState : notnull {
    private sealed class Anchor(IDocumentObject owner) : Attributes<IDocumentObject>(owner) {
        public override void InvalidateLayout() { }

        public override void Layout(Shape shape) => Bounds = new RectangleF(Pivot, SizeF.Empty);

        public override void Draw(Context context, Skin skin) { }
    }

    private static readonly CanvasObjectDefinition<TState> s_definition =
        Conversions.Cast<CanvasObjectDefinition<TState>>(ObjectDeclaration<TMarker>.Definition, typeof(TMarker)).ThrowIfFail();
    private ObjectConnectivity? _connectivity;

    public CanvasObjectHost() : base(s_definition.Named(typeof(TMarker))) => s_definition.Attach(this);

    public CanvasObjectHost(IReader reader) : base(reader) => s_definition.Attach(this);

    public Guid CustomIoId => s_definition.Id;

    Fin<StateSource<T>> IStateHost.State<T>() => Conversions.Cast<StateSource<T>>(Scope.Source, typeof(T));

    public CanvasObjectScope<TState> Scope => field ??= new(this, s_definition);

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
}
