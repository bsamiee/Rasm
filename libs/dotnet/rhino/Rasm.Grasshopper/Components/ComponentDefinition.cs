using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ComponentDefinition(Guid Id, Delegate Solve) : ObjectDefinition(Id) {
    private readonly PortSet? _declared;

    public Func<PortSet, PortSet> Ports { get; init; } = static ports => ports;
    public ThreadingState Threading { get; init; } = ThreadingState.MultiThreaded;
    public NameIconMode IconMode { get; init; }
    public MetaMixing Mixing { get; init; } = MixingBehaviour.Default;

    [System.ComponentModel.Description("Answers an iteration whose inputs stayed the same with its last result. A function over all iterations is sent the changed ones alone, so it reads each by itself")]
    public bool KeepsIterations { get; init; }

    public SolvePhases Phases { get; init; } = new();
    public Option<Action<SolutionData, DisplayBag, CancellationToken>> Display { get; init; }
    public Seq<ViewportWidget> Widgets { get; init; }
    public Func<Bake, Option<Bake>> Bakes { get; init; } = static bake => Some(bake);

    private Option<Side> Expansion { get; init; }

    private static readonly ConditionalWeakTable<ComponentDefinition, Lazy<Fin<PortSet>>> s_layouts = [];

    public ComponentDefinition(Guid id, PortSet declaration) : this(id, declaration.Solve) => _declared = declaration;

    public static ComponentDefinition Construct<T>(Guid id) where T : notnull => new(id, static (T value) => Garden.Pear(value)) { Expansion = Side.Input };

    public static ComponentDefinition Deconstruct<T>(Guid id) where T : notnull => new(id, static (Pear<T> value) => value.Item) { Expansion = Side.Output };

    public Fin<PortSet> Layout
        => s_layouts.GetValue(this, static definition => new(() =>
            (definition._declared is { } declared && declared.Solve.Equals(definition.Solve)
                ? Try.lift(() => definition.Ports(declared)).Run()
                : PortSet.Of(definition.Solve, definition.Ports, definition.Expansion))
                .Bind(ports => Try.lift(() => ports.Handled(definition.Widgets)).Run())
                .MapFail(error => Fault.Of(RhinoReason.Invalid, definition.Id, inner: error)))).Value;

    internal bool Keeps(PortSet ports) => KeepsIterations || ports.Refines;

    internal override (int Inputs, int Outputs) Sides
        => Layout.Map(static ports => (
                ports.Parameters.Sum(static port => port.Placement is Placement.Repeated repeat ? repeat.Minimum : 1),
                ports.Outputs.Count))
            .ThrowIfFail();

    internal override Fin<ObjectFactory> Host<TMarker>()
        => Layout.Bind(Fin<ObjectFactory> (ports) => ports switch {
            { Unresolved.IsEmpty: false } => Error.Many(ports.Unresolved),
            { ReadsSolve: true } when Keeps(ports) => Fault.Of(RhinoReason.Unsupported, (typeof(TMarker), nameof(KeepsIterations))),
            { Variable: true } when !ports.CaseInputs.IsEmpty || ports.Inputs.Exists(static port => port.Placement is Placement.Optional { Hidden: true })
                => Fault.Of(RhinoReason.Unsupported, (typeof(TMarker), typeof(Placement.Repeated), typeof(Placement.Optional))),
            { Variable: true } => Factory<VariableHost<TMarker>>(),
            _ => Factory<ModularHost<TMarker>>(),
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
    internal Unit Applied(Component owner, Func<GrasshopperIO.Name, Guid> located)
        => this switch {
            MixingBehaviour behaviour => behaviour is MixingBehaviour.User
                ? Custom(owner.Parameters, MixingRecipe.CreateDefaultRecipe(owner.Parameters)) : ignore(owner.Parameters.MetaMixingBehaviour = behaviour),
            Func<MixingRecipe, Func<GrasshopperIO.Name, Guid>, MixingRecipe> change
                => Custom(owner.Parameters, change(MixingRecipe.CreateDefaultRecipe(owner.Parameters), located)),
        };

    private static Unit Custom(ComponentParameters parameters, MixingRecipe recipe) {
        parameters.MetaMixingRecipe = recipe;
        parameters.MetaMixingBehaviour = MixingBehaviour.User;
        return unit;
    }
}
