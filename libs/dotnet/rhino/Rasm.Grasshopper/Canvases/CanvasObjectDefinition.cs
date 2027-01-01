using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Skinning;
using Rasm.Editing;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CanvasObjectDefinition<TState>(Guid Id, StoredValueKey<TState> Key, TState Initial) : ObjectDefinition(Id) where TState : notnull {
    internal override (int Inputs, int Outputs) Sides => (0, 0);

    internal override Fin<ObjectFactory> Host<TMarker>() => Factory<CanvasObjectHost<TMarker, TState>>();
}

internal sealed class CanvasObjectHost<TMarker, TState> : DocumentObject, GrasshopperIO.ICustomIoId, IStateHost
    where TMarker : IDefined<ObjectDefinition> where TState : notnull {
    private sealed class Anchor(IDocumentObject owner) : Attributes<IDocumentObject>(owner) {
        public override void InvalidateLayout() { }
        public override void Layout(Shape shape) => Bounds = new RectangleF(Pivot, SizeF.Empty);
        public override void Draw(Context context, Skin skin) { }
    }

    private static readonly CanvasObjectDefinition<TState> s_definition =
        Conversions.Cast<CanvasObjectDefinition<TState>>(ObjectDeclaration<TMarker>.Definition, typeof(TMarker)).ThrowIfFail();

    public CanvasObjectHost() : base(ObjectDeclaration<TMarker>.Label) => s_definition.Attach(this);

    public CanvasObjectHost(GrasshopperIO.IReader reader) : base(reader) {
        ModifyNameAndInfo(ObjectDeclaration<TMarker>.Label.Name, ObjectDeclaration<TMarker>.Label.Info);
        s_definition.Attach(this);
    }

    public Guid CustomIoId => s_definition.Id;

    private StateSource<TState> Source
        => field ??= StateSource.Of(IO.lift(() => this.Held(s_definition.Key, s_definition.Initial)).OnMainThread, this.Changed(s_definition.Key).Feed,
            commit => this.Revise(s_definition.Key, s_definition.Initial, commit.Change, (commit.Name, Nomen.Name))) with { Atomic = true };

    protected override IIcon IconInternal => ObjectDeclaration<TMarker>.Icon(() => base.IconInternal);
    public override Grasshopper2.Doc.Phase Phase => Grasshopper2.Doc.Phase.Irrelevant;
    public override ObjectSolutionState State => ObjectSolutionState.Irrelevant;

    public override IObjectConnectivity Connectivity => field is { Owner: var id } connected && id == InstanceId
        ? connected : field = new ObjectConnectivity(InstanceId);

    Fin<StateSource<T>> IStateHost.State<T>() => Conversions.Cast<StateSource<T>>(Source, typeof(T));
    public override void Expire() { }
    public override SolutionData Compute(Solution solution, CallStack stack) => SolutionData.Empty(solution.Id);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        using IDisposable category = panel.BeginCategory(Nomen.Name);
        _ = s_definition.Panelled(this, panel, []);
    }

    protected override IAttributes CreateAttributes() => new BodyAttributes(new Anchor(this), s_definition.Body);
}
