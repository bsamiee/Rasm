using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasObjectDefinition<TState>(Guid Id, TState Initial, Func<CanvasObjectScope<TState>, Body> Content) : ObjectDefinition(Id) where TState : notnull {
    internal override (int Inputs, int Outputs) Sides => (0, 0);

    internal override Fin<Type> Host<TMarker>() => typeof(CanvasObjectHost<TMarker, TState>);
}

public sealed record CanvasObjectScope<TState>(IDocumentObject Owner, Preference<TState> State) where TState : notnull {
    internal static Name Key { get; } = new(nameof(IStateHost.State));

    public IO<Unit> Update(VerbNoun name, Func<TState, TState> change, Guid gesture)
        => from prior in State.Read
           let next = change(prior)
           from stored in unless(Conversions.Same(prior, next), ObjectValue.Written(Owner, Key, next, name, gesture)).As()
           select unit;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CanvasObjectHost<TMarker, TState> : DocumentObject, ICustomIoId, IStateHost
    where TMarker : IDefined<ObjectDefinition> where TState : notnull {

    // --- [STATE]

    private static readonly CanvasObjectDefinition<TState> s_definition =
        Conversions.Cast<CanvasObjectDefinition<TState>>(TMarker.Definition, typeof(TMarker)).ThrowIfFail();

    public CanvasObjectHost() : base(s_definition.Named(typeof(TMarker))) => s_definition.Attach(this);

    public CanvasObjectHost(IReader reader) : base(reader) => s_definition.Attach(this);

    public Guid CustomIoId => s_definition.Id;

    Fin<StateSource<T>> IStateHost.State<T>() => Conversions.Cast<StateSource<T>>(Scope.State.State, typeof(T));

    private CanvasObjectScope<TState> Scope => field ??= new(this, ObjectValue.Of(this, CanvasObjectScope<TState>.Key, s_definition.Initial, Nomen));

    // --- [HOST]

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TMarker), () => base.IconInternal);

    public override Grasshopper2.Doc.Phase Phase => Grasshopper2.Doc.Phase.Irrelevant;

    public override ObjectSolutionState State => ObjectSolutionState.Irrelevant;

    public override IObjectConnectivity Connectivity => new ObjectConnectivity(InstanceId);

    public override void Expire() { }

    public override SolutionData Compute(Solution solution, CallStack stack) => SolutionData.Empty(solution.Id);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        using IDisposable category = panel.BeginCategory(Nomen.Name);
        _ = s_definition.Panelled(this, panel, []);
    }

    protected override IAttributes CreateAttributes() {
        Body content = s_definition.Content(Scope);
        return new BodyAttributes(new Anchor(this), s_definition.Body.Fold(content,
            static (body, extra) => body with { Parts = body.Parts + extra.Parts, Resizable = body.Resizable && extra.Resizable }));
    }

    // --- [ATTRIBUTES]

    private sealed class Anchor(IDocumentObject owner) : Attributes<IDocumentObject>(owner) {
        public override void InvalidateLayout() { }

        public override void Layout(Shape shape) => Bounds = new RectangleF(Pivot, SizeF.Empty);

        public override void Draw(Context context, Skin skin) { }
    }
}
