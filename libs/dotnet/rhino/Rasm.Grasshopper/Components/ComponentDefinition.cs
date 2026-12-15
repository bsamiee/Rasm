using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using GrasshopperIO;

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

    public static ComponentDefinition Construct<T>(Guid id) where T : notnull => new(id, static (T value) => Garden.Pear(value));

    public static ComponentDefinition Deconstruct<T>(Guid id) where T : notnull => new(id, static (Pear<T> value) => value.Item);

    internal override (int Inputs, int Outputs) Sides {
        get {
            PortSet ports = Ports(PortSet.Of(Solve));
            return (ports.Inputs.Count, ports.Outputs.Count);
        }
    }

    internal override Fin<Type> Host(Type marker)
        => Ports(PortSet.Of(Solve)) switch {
            { Unresolved.IsEmpty: false } ports => Fault.Of(RhinoReason.Missing, marker, inner: Error.Many(ports.Unresolved)),
            var ports when ports.Inputs.Exists(static port => port.Placement is Placement.Repeated) && ports.Inputs.Exists(static port => port.Placement is Placement.Optional)
                => Fault.Of(RhinoReason.Unsupported, (marker, typeof(Placement.Repeated), typeof(Placement.Optional))),
            var ports when ports.Inputs.Exists(static port => port.Placement is Placement.Repeated) => typeof(VariableHost<>).MakeGenericType(marker),
            _ => typeof(ModularHost<>).MakeGenericType(marker),
        };
}

public sealed record SolvePhases {
    public Func<Solution, IO<Unit>> Collecting { get; init; } = static _ => IO.pure(unit);
    public Func<Solution, IO<Unit>> Starting { get; init; } = static _ => IO.pure(unit);
    public Func<Solution, FleetingCustomData, IO<Unit>> Finished { get; init; } = static (_, _) => IO.pure(unit);
    public Func<Port, ITree, IO<ITree>> Tree { get; init; } = static (_, tree) => IO.pure(tree);
}

public closed record MetaMixing {
    public sealed record Standard(MixingBehaviour Behaviour) : MetaMixing;

    public sealed record Recipe(Func<MixingRecipe, Func<Name, Guid>, MixingRecipe> Change) : MetaMixing;

    internal Unit Applied(Component owner, Func<Name, Guid> located) {
        switch (this) {
            case Standard { Behaviour: var behaviour }:
                owner.Parameters.MetaMixingBehaviour = behaviour;
                break;
            case Recipe { Change: var change }:
                owner.Parameters.MetaMixingRecipe = change(MixingRecipe.CreateDefaultRecipe(owner.Parameters), located);
                break;
        }
        return unit;
    }
}
