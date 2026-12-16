using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Skinning;
using GrasshopperIO;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasObjectDefinition<TState>(Guid Id, TState Initial, Func<CanvasObjectScope<TState>, Body> Content) : ObjectDefinition(Id) where TState : notnull {
    internal override Fin<Type> Host(Type marker) => typeof(CanvasObjectHost<,>).MakeGenericType(marker, typeof(TState));
}

public sealed record CanvasObjectScope<TState>(IDocumentObject Owner, Preference<TState> State) where TState : notnull;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CanvasObjectHost<TMarker, TState> : DocumentObject, ICustomIoId, IStateHost<TState>
    where TMarker : IDefined<ObjectDefinition> where TState : notnull {

    // --- [STATE]

    private static readonly CanvasObjectDefinition<TState> s_definition = (CanvasObjectDefinition<TState>)TMarker.Definition;
    private static readonly Name s_key = new(nameof(IStateHost<>.State));

    public CanvasObjectHost() : base(s_definition.Named(typeof(TMarker))) => s_definition.Attach(this);

    public CanvasObjectHost(IReader reader) : base(reader) => s_definition.Attach(this);

    public Guid CustomIoId => s_definition.Id;

    StateSource<TState> IStateHost<TState>.State => Stored.State;

    private Preference<TState> Stored => ObjectValue.Of(this, s_key, s_definition.Initial, Nomen);

    // --- [HOST]

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TMarker), () => base.IconInternal);

    public override Grasshopper2.Doc.Phase Phase => Grasshopper2.Doc.Phase.Irrelevant;

    public override ObjectSolutionState State => ObjectSolutionState.Irrelevant;

    public override IObjectConnectivity Connectivity => new ObjectConnectivity(InstanceId);

    public override void Expire() { }

    public override SolutionData Compute(Solution solution, CallStack stack) => SolutionData.Empty(solution.Id);

    protected override IAttributes CreateAttributes() => new BodyAttributes(new Anchor(this), s_definition.Content(new CanvasObjectScope<TState>(this, Stored)));

    // --- [ATTRIBUTES]

    private sealed class Anchor(IDocumentObject owner) : Attributes<IDocumentObject>(owner), IResponsive {
        public Responses Responder { get; } = new ResponseHooks();

        public override void InvalidateLayout() { }

        public override void Layout(Shape shape) => Bounds = new RectangleF(Pivot, SizeF.Empty);

        public override void Draw(Context context, Skin skin) { }
    }
}
