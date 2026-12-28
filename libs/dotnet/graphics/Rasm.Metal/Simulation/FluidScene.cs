using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATTER]

public sealed record AmbientFluid : INamedValues<AmbientFluid> {
    public static AmbientFluid Air { get; } = new();

    public static AmbientFluid Water { get; } = new() {
        Density = Density.FromKilogramsPerCubicMeter(998.2), Viscosity = KinematicViscosity.FromSquareMetersPerSecond(1.004e-6), Oxygen = 0f,
        Expansion = CoefficientOfThermalExpansion.FromPerKelvin(2.07e-4),
    };

    public static Seq<(string Name, AmbientFluid Value)> NamedValues { get; } = [(nameof(Air), Air), (nameof(Water), Water)];

    public UnitsNet.Temperature Temperature { get; init; } = UnitsNet.Temperature.FromKelvins(293.15);

    public Density Density { get; init; } = Density.FromKilogramsPerCubicMeter(1.204);

    public KinematicViscosity Viscosity { get; init; } = KinematicViscosity.FromSquareMetersPerSecond(1.516e-5);

    [Range(0d, 1d)] public float Oxygen { get; init; } = 0.232f;

    public CoefficientOfThermalExpansion Expansion { get; init; }

    internal simulation_medium Carrier => new() { density = (float)Density.KilogramsPerCubicMeter, viscosity = (float)Viscosity.SquareMetersPerSecond * (float)Density.KilogramsPerCubicMeter };
}

public sealed record Matter {
    public Followed<UnitsNet.Temperature> Temperature { get; init; }

    public Followed<float> Fuel { get; init; }

    public Followed<Density> Smoke { get; init; }

    public Followed<float> Products { get; init; }

    public Followed<Vector3> Color { get; init; } = Vector3.One;

    internal (simulation_matter Record, Seq<FieldPart.Following> Follows) Stated(nint within, UnitsNet.Temperature otherwise) {
        StatedNumber heat = (Temperature == default ? otherwise : Temperature).Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.temperature), 1u, static held => new((float)held.Kelvins));
        StatedNumber fuel = Fuel.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.fuel), 1u, static share => new(share));
        StatedNumber smoke = Smoke.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.smoke), 1u, static held => new((float)held.KilogramsPerCubicMeter));
        StatedNumber products = Products.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.products), 1u, static share => new(share));
        StatedNumber color = Color.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.color), 3u, static held => new(held, 0f));
        return (new simulation_matter { temperature = heat.Value.X, fuel = fuel.Value.X, smoke = smoke.Value.X, products = products.Value.X, color = color.Value.AsVector3() },
            heat.Follows + fuel.Follows + smoke.Follows + products.Follows + color.Follows);
    }
}

public sealed record MatterRates {
    public Followed<Frequency> Temperature { get; init; }
    public Followed<Frequency> Fuel { get; init; }
    public Followed<Frequency> Smoke { get; init; }
    public Followed<Frequency> Products { get; init; }

    public Followed<Frequency> Color { get; init; }

    public static MatterRates Alike(Followed<Frequency> rate) => new() { Temperature = rate, Fuel = rate, Smoke = rate, Products = rate };

    internal (simulation_matter_rates Record, Seq<FieldPart.Following> Follows) Stated(nint within) {
        StatedNumber temperature = Rate(Temperature, Field.Offset(static (ref simulation_matter_rates row) => ref row.temperature));
        StatedNumber fuel = Rate(Fuel, Field.Offset(static (ref simulation_matter_rates row) => ref row.fuel));
        StatedNumber smoke = Rate(Smoke, Field.Offset(static (ref simulation_matter_rates row) => ref row.smoke));
        StatedNumber products = Rate(Products, Field.Offset(static (ref simulation_matter_rates row) => ref row.products));
        StatedNumber color = Rate(Color, Field.Offset(static (ref simulation_matter_rates row) => ref row.color));
        return (new simulation_matter_rates { temperature = temperature.Value.X, fuel = fuel.Value.X, smoke = smoke.Value.X, products = products.Value.X, color = color.Value.X },
            temperature.Follows + fuel.Follows + smoke.Follows + products.Follows + color.Follows);

        StatedNumber Rate(Followed<Frequency> rate, int member) => rate.Stated(within + member, 1u, static held => new((float)held.PerSecond));
    }
}

// --- [SOURCES]

public closed record FluidSupply(Matter Matter) {
    public sealed record Toward(Matter Matter, MatterRates Rates) : FluidSupply(Matter);

    public sealed record Added(Matter Matter) : FluidSupply(Matter);

    public sealed record Total(MassFlow Fuel = default, MassFlow Smoke = default, MassFlow Products = default)
        : FluidSupply(new Matter { Fuel = 1f, Smoke = Density.FromKilogramsPerCubicMeter(1), Products = 1f }) {
        public static Total Burner(Power power, Fuel fuel) => new(Fuel: MassFlow.FromKilogramsPerSecond(power.Watts / fuel.Heat.Value.JoulesPerKilogram));

        public static Total Burner(UnitsNet.Length height, UnitsNet.Length width, Fuel fuel)
            => Burner(Power.FromKilowatts(double.Pow((height.Meters.ToDouble() + 1.02d * width.Meters.ToDouble()) / 0.235d, 2.5d)), fuel);
    }

    internal (simulation_fluid_source Record, Seq<FieldPart.Following> Follows) Stated(simulation_fluid_source source, AmbientFluid medium) {
        Frequency whole = Frequency.FromPerSecond(1);
        (MatterRates paced, simulation_supply supply, UnitsNet.Temperature otherwise) = this switch {
            Toward { Rates: var rates } => (rates, simulation_supply.toward, medium.Temperature),
            Added => (MatterRates.Alike(whole) with { Smoke = Matter.Smoke == default ? default : whole }, simulation_supply.added, default(UnitsNet.Temperature)),
            Total total => (new MatterRates {
                Temperature = whole, Fuel = Frequency.FromPerSecond(total.Fuel.KilogramsPerSecond), Smoke = Frequency.FromPerSecond(total.Smoke.KilogramsPerSecond), Products = Frequency.FromPerSecond(total.Products.KilogramsPerSecond),
            }, simulation_supply.total, default(UnitsNet.Temperature)),
        };
        (simulation_matter matter, Seq<FieldPart.Following> given) = Matter.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.matter), otherwise);
        (simulation_matter_rates pace, Seq<FieldPart.Following> timed) = paced.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.rates));
        return (source with { matter = matter, rates = pace, supply = supply }, given + timed);
    }
}

public sealed record FluidSource(SimulationShape Shape) {
    public Option<FluidSupply> Supply { get; init; }

    public Followed<float> Fraction { get; init; }

    public Followed<Frequency> Replacement { get; init; }

    public Followed<Vector3> Velocity { get; init; }

    public Mouth Mouth { get; init; } = Mouth.Default;

    public Followed<Frequency> Push { get; init; }

    public Followed<Vector3> Force { get; init; }

    public Followed<Frequency> Expansion { get; init; }

    public NodaTime.Duration Start { get; init; }

    public Option<NodaTime.Duration> End { get; init; }

    internal (simulation_fluid_source Record, Seq<FieldPart.Following> Follows) Stated(AmbientFluid medium) {
        StatedNumber fraction = Fraction.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.fraction), 1u, static share => new(share));
        StatedNumber replacement = Replacement.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.replacement), 1u, static rate => new((float)rate.PerSecond));
        StatedNumber velocity = Velocity.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.velocity), 3u, static way => new(way, 0f));
        StatedNumber push = Push.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.push), 1u, static rate => new((float)rate.PerSecond));
        StatedNumber force = Force.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.force), 3u, static held => new(held, 0f));
        StatedNumber expansion = Expansion.Stated(Field.Offset(static (ref simulation_fluid_source row) => ref row.expansion), 1u, static rate => new((float)rate.PerSecond));
        (simulation_mouth mouth, Seq<FieldPart.Following> eddies) = Mouth.Stated();
        simulation_fluid_source moved = new() {
            matter = new simulation_matter { color = Vector3.One }, velocity = velocity.Value.AsVector3(), push = push.Value.X, force = force.Value.AsVector3(), expansion = expansion.Value.X,
            active = new Vector2((float)Start.TotalSeconds, End.Map(static end => (float)end.TotalSeconds).IfNone(float.MaxValue)), mouth = mouth, fraction = fraction.Value.X, replacement = replacement.Value.X,
        };
        (simulation_fluid_source record, Seq<FieldPart.Following> supplied) = Supply.Map(supply => supply.Stated(moved, medium)).IfNone((moved, []));
        return (record, supplied + fraction.Follows + replacement.Follows + velocity.Follows + push.Follows + force.Follows + expansion.Follows + StatedNumber.Within(Field.Offset(static (ref simulation_fluid_source row) => ref row.mouth), eddies));
    }
}

// --- [SCENE]

public sealed record FluidScene {
    public Steam Vapor { get; init; } = Steam.Default;

    public Mixture Mixture { get; init; } = Mixture.Single;

    public AmbientFluid Medium { get; init; } = AmbientFluid.Air;

    public Vector3 Wind { get; init; }

    public Seq<AirLevel> Levels { get; init; }

    public UnitsNet.Length Elevation { get; init; }

    public Followed<Frequency> Drag { get; init; }

    public Vector3 Gravity { get; init; } = new(0f, 0f, -9.81f);

    public float Buoyancy { get; init; } = 1f;

    public KinematicViscosity Diffusivity { get; init; }

    public Followed<Frequency> Confinement { get; init; }

    [Range(0d, 1d)] public float Sharpness { get; init; } = 1f;

    public MatterRates Fading { get; init; } = new();

    public Option<Fuel> Fuel { get; init; }

    public Seq<FluidSource> Sources { get; init; }

    public Seq<SimulationBody> Bodies { get; init; }

    public NodaTime.Duration Renewal { get; init; }

    public Seq<FluidQuantity> Tracked { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer) {
        nint fluid = Field.Offset(static (ref simulation_fluid_scene row) => ref row.fluid);
        StatedNumber drag = Drag.Stated(fluid + Field.Offset(static (ref simulation_fluid_parameters row) => ref row.drag), 1u, static rate => new((float)rate.PerSecond));
        StatedNumber confinement = Confinement.Stated(fluid + Field.Offset(static (ref simulation_fluid_parameters row) => ref row.confinement), 1u, static rate => new((float)rate.PerSecond));
        (simulation_matter_rates fading, Seq<FieldPart.Following> lost) = Fading.Stated(fluid + Field.Offset(static (ref simulation_fluid_parameters row) => ref row.fading));
        (simulation_fuel fuel, Seq<FieldPart.Following> burned) = Fuel.Map(static fuel => fuel.Stated()).IfNone((default, []));
        Seq<(simulation_fluid_source Record, Seq<FieldPart.Following> Follows)> sources = Sources.Map(source => source.Stated(Medium)).Strict();
        return BoundFields.Of(renderer, Sources.Map(static source => source.Shape) + Bodies.Map(static body => body.Shape),
            new FollowedRow(0, 0, drag.Follows + confinement.Follows + lost + StatedNumber.Within(Field.Offset(static (ref simulation_fluid_scene row) => ref row.fuel), burned)).Cons(
                FollowedRow.Of(Field.Offset(static (ref simulation_fluid_scene row) => ref row.sources), sources, static source => source.Follows)
                + FollowedRow.Of(Field.Offset(static (ref simulation_fluid_scene row) => ref row.bodies), Bodies, static body => body.Follows)))
            .Map(fields => {
                simulation_fluid_source[] given = [.. Sources.Zip(sources, (source, stated) => stated.Record with { shape = source.Shape.Record(fields) })];
                simulation_body[] standing = [.. Bodies.Map(body => body.Record(fields))];
                shading_weather_level[] around = [.. Levels.Map(static level => level.Parameters())];
                return new BoundScene((_, pins) => (nint)pins.Of<simulation_fluid_scene>(new[] {
                    new simulation_fluid_scene {
                        fluid = new simulation_fluid_parameters {
                            gravity = Gravity, buoyancy = Buoyancy, wind = Wind, drag = drag.Value.X, fading = fading, viscosity = (float)Medium.Viscosity.SquareMetersPerSecond,
                            diffusivity = (float)Diffusivity.SquareMetersPerSecond, confinement = confinement.Value.X, sharpness = Sharpness,
                        },
                        fuel = fuel,
                        air = new simulation_air {
                            temperature = (float)Medium.Temperature.Kelvins, density = (float)Medium.Density.KilogramsPerCubicMeter, oxygen = Medium.Oxygen, expansion = (float)Medium.Expansion.PerKelvin,
                        },
                        tracked = Tracked.Fold(0u, static (kept, quantity) => kept | (1u << (int)quantity)), passing = BoundFields.Passing(fields.Shown),
                        sources = new() { first = pins.Of<simulation_fluid_source>(given), count = (uint)given.Length }, bodies = new() { first = pins.Of<simulation_body>(standing), count = (uint)standing.Length },
                        follows = fields.Stated(pins), levels = new() { first = pins.Of<shading_weather_level>(around), count = (uint)around.Length }, elevation = (float)Elevation.Meters, renewal = (float)Renewal.TotalSeconds,
                        mixture = Mixture.Parameters(),
                        vapor = new() { temperature = (float)Vapor.Temperature.Kelvins, water = Vapor.Water, humidity = Vapor.Humidity, undiluted = Vapor.Undiluted },
                    },
                }));
            });
    }
}

public sealed record FluidResolution(UnitsNet.Length Cell) {
    [Range(1, SimulationNative.simulation_most_refinement)] public uint Refinement { get; init; } = 1u;

    [Range(0.1d, 10d)] public float Courant { get; init; } = 2f;

    [Range(1, SimulationNative.simulation_most_steps)] public uint Steps { get; init; } = 8u;

    [Range(1, SimulationNative.simulation_most_cycles)] public uint Cycles { get; init; } = 4u;

    public PressureSolver Solver { get; init; }

    public FluidScheme Scheme { get; init; }

    [Range(0d, 1d)] public float Sleep { get; init; }

    internal simulation_resolution Record => new() { cell = (float)Cell.Meters, refinement = Refinement, courant = Courant, steps = Steps, cycles = Cycles, solver = Solver, scheme = Scheme, sleep = Sleep };
}
