using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;

namespace Rasm.Grasshopper.Components;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ComponentDefinition(Guid Id, Delegate Solve) : ObjectDefinition(Id) {
    public Func<PortSet, PortSet> Ports { get; init; } = static ports => ports;
    public ThreadingState Threading { get; init; } = ThreadingState.MultiThreaded;
    public NameIconMode IconMode { get; init; }
    public MetaMixing Mixing { get; init; } = new MetaMixing.Standard(MixingBehaviour.Default);
    public SolvePhases Phases { get; init; } = new();
    public Option<Action<SolutionData, DisplayBag, CancellationToken>> Display { get; init; }
    public Func<Bake, Option<Bake>> Bakes { get; init; } = static bake => Some(bake);

    private Option<Side> Expansion { get; init; }

    public static ComponentDefinition Construct<T>(Guid id) where T : notnull => new(id, static (T value) => Garden.Pear(value)) { Expansion = Side.Input };

    public static ComponentDefinition Deconstruct<T>(Guid id) where T : notnull => new(id, static (Pear<T> value) => value.Item) { Expansion = Side.Output };

    private static readonly ConditionalWeakTable<ComponentDefinition, Lazy<Fin<PortSet>>> s_layouts = [];

    internal Fin<PortSet> Layout
        => s_layouts.GetValue(this, static definition => new(() =>
            Try.lift(() => PortSet.Of(definition.Solve, definition.Ports, definition.Expansion)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Invalid, definition.Id, inner: error)))).Value;

    internal bool Timed
        => Solve.Method.GetParameters().Any(static parameter => parameter.ParameterType == typeof(AnimationFrame) || parameter.ParameterType == typeof(Option<AnimationFrame>));

    internal override (int Inputs, int Outputs) Sides
        => Layout.Map(static ports => (
                ports.Parameters.Sum(static port => port.Placement is Placement.Repeated repeat ? repeat.Minimum : 1),
                ports.Outputs.Count))
            .ThrowIfFail();

    internal override Fin<Type> Host<TMarker>()
        => Layout.Bind(static Fin<Type> (ports) => ports switch {
            { Unresolved.IsEmpty: false } => Error.Many(ports.Unresolved),
            { Variable: true } when !ports.CaseInputs.IsEmpty || ports.Inputs.Exists(static port => port.Placement is Placement.Optional { Hidden: true })
                => Fault.Of(RhinoReason.Unsupported, (typeof(TMarker), typeof(Placement.Repeated), typeof(Placement.Optional))),
            { Variable: true } => typeof(VariableHost<TMarker>),
            _ => typeof(ModularHost<TMarker>),
        });
}

public sealed record SolvePhases {
    public Func<Solution, IO<Unit>> Collecting { get; init; } = static _ => IO.pure(unit);
    public Func<Solution, IO<Unit>> Starting { get; init; } = static _ => IO.pure(unit);
    public Func<Solution, FleetingCustomData, IO<Unit>> Finished { get; init; } = static (_, _) => IO.pure(unit);
    public Func<Port, ITree, IO<ITree>> Tree { get; init; } = static (_, tree) => IO.pure(tree);
    public Option<Func<Solution, SolutionData, IO<Unit>>> Accepting { get; init; }
}

public closed record MetaMixing {
    public sealed record Standard(MixingBehaviour Behaviour) : MetaMixing;

    public sealed record Recipe(Func<MixingRecipe, Func<GrasshopperIO.Name, Guid>, MixingRecipe> Change) : MetaMixing;

    internal Unit Applied(Component owner, Func<GrasshopperIO.Name, Guid> located)
        => this switch {
            Standard { Behaviour: MixingBehaviour.User } => Custom(owner.Parameters, MixingRecipe.CreateDefaultRecipe(owner.Parameters)),
            Standard { Behaviour: var behaviour } => ignore(owner.Parameters.MetaMixingBehaviour = behaviour),
            Recipe { Change: var change } => Custom(owner.Parameters, change(MixingRecipe.CreateDefaultRecipe(owner.Parameters), located)),
        };

    private static Unit Custom(ComponentParameters parameters, MixingRecipe recipe) {
        parameters.MetaMixingRecipe = recipe;
        parameters.MetaMixingBehaviour = MixingBehaviour.User;
        return unit;
    }
}
