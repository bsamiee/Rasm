using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Skinning;
using GrasshopperIO;
using Rasm.Editing;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CanvasObjectDefinition<TState>(Guid Id, StoredValueKey<TState> Key, TState Initial) : ObjectDefinition(Id) where TState : notnull {
    internal override (int Inputs, int Outputs) Sides => (0, 0);

    internal override Fin<ObjectFactory> Host<TMarker>() => Factory<CanvasObjectHost<TMarker, TState>>();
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

    public CanvasObjectHost(IReader reader) : base(reader) {
        _ = s_definition.Renamed(this, typeof(TMarker));
        s_definition.Attach(this);
    }

    public Guid CustomIoId => s_definition.Id;

    private StateSource<TState> Source
        => field ??= this.Setting(s_definition.Key, s_definition.Initial, Nomen) switch {
            var held => StateSource.Of(held.Read, held.State.Changed,
                commit => this.Revise(s_definition.Key, s_definition.Initial, commit.Change, (commit.Name, Nomen.Name))) with { Atomic = true },
        };

    Fin<StateSource<T>> IStateHost.State<T>() => Conversions.Cast<StateSource<T>>(Source, typeof(T));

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

    protected override IAttributes CreateAttributes() => new BodyAttributes(new Anchor(this), s_definition.Body);
}
