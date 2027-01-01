using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ComponentDefinition(Guid Id, Delegate Solve) : ObjectDefinition(Id) {
    private static readonly ConditionalWeakTable<ComponentDefinition, Lazy<Fin<PortSet>>> s_layouts = [];

    private readonly PortSet? _declared;

    public Func<PortSet, PortSet> Ports { get; init; } = static ports => ports;
    public ThreadingState Threading { get; init; } = ThreadingState.MultiThreaded;
    public NameIconMode IconMode { get; init; }
    public MetaMixing Mixing { get; init; } = MixingBehaviour.Default;
    public bool KeepsIterations { get; init; }
    public SolvePhases Phases { get; init; } = new();
    public Option<Action<SolutionData, DisplayBag, CancellationToken>> Display { get; init; }
    public Seq<ViewportWidget> Widgets { get; init; }
    public Func<Bake, Option<Bake>> Bakes { get; init; } = static bake => Some(bake);
    private Option<Side> Expansion { get; init; }

    public ComponentDefinition(Guid id, PortSet declaration) : this(id, declaration.Solve) => _declared = declaration;

    public Fin<PortSet> Layout
        => s_layouts.GetValue(this, static definition => new(() =>
            (definition._declared is { } declared && declared.Solve.Equals(definition.Solve)
                ? Try.lift(() => definition.Ports(declared)).Run()
                : PortSet.Of(definition.Solve, definition.Ports, definition.Expansion))
                .Bind(ports => Try.lift(() => ports.Handled(definition.Widgets)).Run())
                .MapFail(error => Fault.Of(RhinoReason.Invalid, definition.Id, inner: error)))).Value;

    internal override (int Inputs, int Outputs) Sides
        => Layout.Map(static ports => (
                ports.Parameters.Sum(static port => port.Placement is Placement.Repeated repeat ? repeat.Minimum : 1),
                ports.Outputs.Count))
            .ThrowIfFail();

    public static ComponentDefinition Construct<T>(Guid id) where T : notnull => new(id, static (T value) => Garden.Pear(value)) { Expansion = Side.Input };
    public static ComponentDefinition Deconstruct<T>(Guid id) where T : notnull => new(id, static (Pear<T> value) => value.Item) { Expansion = Side.Output };

    internal bool Keeps(PortSet ports) => KeepsIterations || ports.Refines;

    internal override Fin<ObjectFactory> Host<TMarker>()
        => Layout.Bind(Fin<ObjectFactory> (ports) => ports switch {
            { Unresolved.IsEmpty: false } => Error.Many(ports.Unresolved),
            { ReadsSolve: true } when Keeps(ports) => Fault.Of(RhinoReason.Unsupported, (typeof(TMarker), nameof(KeepsIterations))),
            { Variable: true } when !ports.CaseInputs.IsEmpty || ports.Inputs.Exists(static port => port.Placement is Placement.Optional { Hidden: true })
                => Fault.Of(RhinoReason.Unsupported, (typeof(TMarker), typeof(Placement.Repeated), typeof(Placement.Optional))),
            { Variable: true } => Factory<IDeclaredHost<TMarker>.Variable>(),
            _ => Factory<IDeclaredHost<TMarker>.Modular>(),
        });
}

public sealed record SolvePhases {
    public Func<Solution, IO<Unit>> Collecting { get; init; } = static _ => IO.pure(unit);
    public Func<Solution, IO<Unit>> Starting { get; init; } = static _ => IO.pure(unit);
    public Func<Solution, FleetingCustomData, IO<Unit>> Finished { get; init; } = static (_, _) => IO.pure(unit);
    public Func<Port, ITree, IO<ITree>> Tree { get; init; } = static (_, tree) => IO.pure(tree);
    public Option<Func<Solution, SolutionData, IO<Unit>>> Accepting { get; init; }
}

public readonly union MetaMixing(MixingBehaviour, Func<MixingRecipe, Func<GrasshopperIO.Name, Guid>, MixingRecipe>) {
    internal Unit Applied(ComponentParameters parameters) {
        Guid Located(GrasshopperIO.Name key) => parameters.FirstOrDefault(parameter => PortCodec.Keyed(parameter) == key)?.InstanceId ?? Guid.Empty;
        (parameters.MetaMixingRecipe, parameters.MetaMixingBehaviour) = this switch {
            MixingBehaviour behaviour when behaviour is not MixingBehaviour.User => (parameters.MetaMixingRecipe, behaviour),
            MixingBehaviour => (MixingRecipe.CreateDefaultRecipe(parameters), MixingBehaviour.User),
            Func<MixingRecipe, Func<GrasshopperIO.Name, Guid>, MixingRecipe> change => (change(MixingRecipe.CreateDefaultRecipe(parameters), Located), MixingBehaviour.User),
        };
        return unit;
    }
}
