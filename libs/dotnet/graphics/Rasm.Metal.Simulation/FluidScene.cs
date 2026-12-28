using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Patterns;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATTER]

[Description("What fills a box at rest and stands outside its open sides, or what particles fly through")]
public sealed record Medium : INamedValues<Medium> {
    public static Medium Air { get; } = new();

    public static Medium Water { get; } = new() {
        Density = Density.FromKilogramsPerCubicMeter(998.2), Viscosity = KinematicViscosity.FromSquareMetersPerSecond(1.004e-6), Oxygen = 0f,
        Expansion = CoefficientOfThermalExpansion.FromPerKelvin(2.07e-4),
    };

    public static Seq<(string Name, Medium Value)> NamedValues { get; } = [(nameof(Air), Air), (nameof(Water), Water)];

    public UnitsNet.Temperature Temperature { get; init; } = UnitsNet.Temperature.FromKelvins(293.15);

    public Density Density { get; init; } = Density.FromKilogramsPerCubicMeter(1.204);

    public KinematicViscosity Viscosity { get; init; } = KinematicViscosity.FromSquareMetersPerSecond(1.516e-5);

    [Description("Mass share of oxygen")]
    [Range(0d, 1d)] public float Oxygen { get; init; } = 0.232f;

    [Description("Share its volume grows by for each kelvin. Zero for a gas, which grows as its absolute temperature does")]
    public CoefficientOfThermalExpansion Expansion { get; init; }

    internal simulation_medium Carrier => new() { density = (float)Density.KilogramsPerCubicMeter, viscosity = (float)Viscosity.SquareMetersPerSecond * (float)Density.KilogramsPerCubicMeter };
}

[Description("What a flow carries")]
public sealed record Matter {
    [Description("Omit for that of the medium, or for no rise where matter is added")]
    public Followed<UnitsNet.Temperature> Temperature { get; init; }

    [Description("Mass share of the gas that can still burn")]
    public Followed<float> Fuel { get; init; }

    [Description("Mass of smoke, dust or dye in a cubic meter")]
    public Followed<Density> Smoke { get; init; }

    [Description("Mass share of the gas that has burned, which takes the place of oxygen")]
    public Followed<float> Products { get; init; }

    [Description("Color of the smoke in linear light. 1 leaves it as it is drawn. Each number of a picture gives its own colors")]
    public Followed<Vector3> Color { get; init; } = Vector3.One;

    internal (simulation_matter Record, Seq<FieldPart.Following> Follows) Stated(nint within, UnitsNet.Temperature otherwise) {
        StatedNumber heat = (Temperature == default ? otherwise : Temperature).Stated<simulation_matter>(nameof(simulation_matter.temperature), 1u, static held => new((float)held.Kelvins), within);
        StatedNumber fuel = Fuel.Stated<simulation_matter>(nameof(simulation_matter.fuel), 1u, static share => new(share), within);
        StatedNumber smoke = Smoke.Stated<simulation_matter>(nameof(simulation_matter.smoke), 1u, static held => new((float)held.KilogramsPerCubicMeter), within);
        StatedNumber products = Products.Stated<simulation_matter>(nameof(simulation_matter.products), 1u, static share => new(share), within);
        StatedNumber color = Color.Stated<simulation_matter>(nameof(simulation_matter.color), 3u, static held => new(held, 0f), within);
        return (new simulation_matter { temperature = heat.Value.X, fuel = fuel.Value.X, smoke = smoke.Value.X, products = products.Value.X, color = color.Value.AsVector3() },
            heat.Follows + fuel.Follows + smoke.Follows + products.Follows + color.Follows);
    }
}

[Description("How quickly each thing a flow carries changes. Zero leaves it alone")]
public sealed record MatterRates {
    public Followed<Frequency> Temperature { get; init; }
    public Followed<Frequency> Fuel { get; init; }
    public Followed<Frequency> Smoke { get; init; }
    public Followed<Frequency> Products { get; init; }

    [Description("How quickly smoke that already stands there changes color")]
    public Followed<Frequency> Color { get; init; }

    [Description("One rate for all the matter, which leaves the color of standing smoke alone")]
    public static MatterRates Alike(Followed<Frequency> rate) => new() { Temperature = rate, Fuel = rate, Smoke = rate, Products = rate };

    internal (simulation_matter_rates Record, Seq<FieldPart.Following> Follows) Stated(nint within) {
        StatedNumber temperature = Rate(Temperature, nameof(simulation_matter_rates.temperature));
        StatedNumber fuel = Rate(Fuel, nameof(simulation_matter_rates.fuel));
        StatedNumber smoke = Rate(Smoke, nameof(simulation_matter_rates.smoke));
        StatedNumber products = Rate(Products, nameof(simulation_matter_rates.products));
        StatedNumber color = Rate(Color, nameof(simulation_matter_rates.color));
        return (new simulation_matter_rates { temperature = temperature.Value.X, fuel = fuel.Value.X, smoke = smoke.Value.X, products = products.Value.X, color = color.Value.X },
            temperature.Follows + fuel.Follows + smoke.Follows + products.Follows + color.Follows);

        StatedNumber Rate(Followed<Frequency> rate, string member) => rate.Stated<simulation_matter_rates>(member, 1u, static held => new((float)held.PerSecond), within);
    }
}

// --- [SOURCES]

public closed record FluidSupply(Matter Matter) {
    [Description("What lies inside turns into this matter, each part of it at its rate")]
    public sealed record Toward(Matter Matter, MatterRates Rates) : FluidSupply(Matter);

    [Description("What lies inside gains this matter every second")]
    public sealed record Added(Matter Matter) : FluidSupply(Matter);

    [Description("The whole shape gives so much every second, whatever its size, as a burner or a chimney is measured. What a mask and the walls leave of the shape gives all of it. "
        + "The matter states shares of these flows, the color of the smoke, and a rise in kelvins a second")]
    public sealed record Total(MassFlow Fuel = default, MassFlow Smoke = default, MassFlow Products = default)
        : FluidSupply(new Matter { Fuel = 1f, Smoke = Density.FromKilogramsPerCubicMeter(1), Products = 1f }) {
        [Description("A burner of so much power")]
        public static Total Burner(Power power, Fuel fuel) => new(Fuel: MassFlow.FromKilogramsPerSecond(power.Watts / fuel.Heat.Value.JoulesPerKilogram));
    }

    internal (simulation_fluid_source Record, Seq<FieldPart.Following> Follows) Stated(simulation_fluid_source source, Medium medium) {
        Frequency whole = Frequency.FromPerSecond(1);
        (MatterRates paced, simulation_supply supply, UnitsNet.Temperature otherwise) = this switch {
            Toward { Rates: var rates } => (rates, simulation_supply.toward, medium.Temperature),
            Added => (MatterRates.Alike(whole) with { Smoke = Matter.Smoke == default ? default : whole }, simulation_supply.added, default(UnitsNet.Temperature)),
            Total total => (new MatterRates {
                Temperature = whole, Fuel = Frequency.FromPerSecond(total.Fuel.KilogramsPerSecond), Smoke = Frequency.FromPerSecond(total.Smoke.KilogramsPerSecond), Products = Frequency.FromPerSecond(total.Products.KilogramsPerSecond),
            }, simulation_supply.total, default(UnitsNet.Temperature)),
        };
        (simulation_matter matter, Seq<FieldPart.Following> given) = Matter.Stated(StatedNumber.Place<simulation_fluid_source>(nameof(simulation_fluid_source.matter)), otherwise);
        (simulation_matter_rates pace, Seq<FieldPart.Following> timed) = paced.Stated(StatedNumber.Place<simulation_fluid_source>(nameof(simulation_fluid_source.rates)));
        return (source with { matter = matter, rates = pace, supply = supply }, given + timed);
    }
}

[Description("Place that feeds, heats, stains, clears or pushes a flow")]
public sealed record FluidSource(SimulationShape Shape) {
    [Description("Omit for a source that only moves what is there")]
    public Option<FluidSupply> Supply { get; init; }

    [Description("Velocity the flow inside the source reaches, in meters a second")]
    public Followed<Vector3> Velocity { get; init; }

    [Description("How quickly it reaches that velocity. Zero leaves the motion alone")]
    public Followed<Frequency> Push { get; init; }

    [Description("Force on what lies inside, in newtons for each cubic meter")]
    public Followed<Vector3> Force { get; init; }

    [Description("Volume added for each volume of the source and second")]
    public Followed<Frequency> Expansion { get; init; }

    public NodaTime.Duration Start { get; init; }

    [Description("Omit for a source that never stops")]
    public Option<NodaTime.Duration> End { get; init; }

    internal (simulation_fluid_source Record, Seq<FieldPart.Following> Follows) Stated(Medium medium) {
        StatedNumber velocity = Velocity.Stated<simulation_fluid_source>(nameof(simulation_fluid_source.velocity), 3u, static way => new(way, 0f));
        StatedNumber push = Push.Stated<simulation_fluid_source>(nameof(simulation_fluid_source.push), 1u, static rate => new((float)rate.PerSecond));
        StatedNumber force = Force.Stated<simulation_fluid_source>(nameof(simulation_fluid_source.force), 3u, static held => new(held, 0f));
        StatedNumber expansion = Expansion.Stated<simulation_fluid_source>(nameof(simulation_fluid_source.expansion), 1u, static rate => new((float)rate.PerSecond));
        simulation_fluid_source moved = new() {
            matter = new simulation_matter { color = Vector3.One }, velocity = velocity.Value.AsVector3(), push = push.Value.X, force = force.Value.AsVector3(), expansion = expansion.Value.X,
            active = new Vector2((float)Start.TotalSeconds, End.Map(static end => (float)end.TotalSeconds).IfNone(float.PositiveInfinity)),
        };
        (simulation_fluid_source record, Seq<FieldPart.Following> supplied) = Supply.Map(supply => supply.Stated(moved, medium)).IfNone((moved, []));
        return (record, supplied + velocity.Follows + push.Follows + force.Follows + expansion.Follows);
    }
}

// --- [SCENE]

public enum FluidQuantity {
    [Description("Meters a second in three channels, each on the lower face of its cell")] Velocity = (int)simulation_quantity.velocity,
    [Description("Pascals above the matter at rest")] Pressure = (int)simulation_quantity.pressure,
    [Description("Kelvins")] Temperature = (int)simulation_quantity.temperature,
    [Description("Mass share of the gas that can still burn")] Fuel = (int)simulation_quantity.fuel,
    [Description("Kilograms of smoke, dust or dye in a cubic meter")] Smoke = (int)simulation_quantity.smoke,
    [Description("Mass share of the gas that has burned")] Products = (int)simulation_quantity.products,
    [Description("Kilograms of fuel burned in a cubic meter each second, for a flow whose fuel burns or that tracks it")] Burning = (int)simulation_quantity.burning,
    [Description("Watts of burning in a cubic meter, for a flow whose fuel burns or that tracks it")] Heat = (int)simulation_quantity.heat,
    [Description("Color of the smoke, for a flow that has dyed or tracked it")] Color = (int)simulation_quantity.color,
    [Description("Mean seconds since the smoke was given, for a flow that has tracked it")] Age = (int)simulation_quantity.age,
    [Description("Share of each cell no wall fills, for a flow that has had something standing in it")] Openness = (int)simulation_quantity.openness,
    [Description("Twice the rate at which the flow turns about each axis, then its length, for a flow that tracks it")] Vorticity = (int)simulation_quantity.vorticity,
    [Description("Volume that leaves each volume in a second, for a flow that tracks it")] Divergence = (int)simulation_quantity.divergence,
    [Description("Meters a second at the middle of each cell, for a flow that tracks it")] Motion = (int)simulation_quantity.motion,
}

[Description("Smoke, fire, wind or ink in water: what fills the box, what flows into it and what stands in the way")]
public sealed record FluidScene {
    public Medium Medium { get; init; } = Medium.Air;

    [Description("Travel of the medium outside open sides, in meters a second. The velocity of a weather's wind at the height of a chimney gives the wind of that weather")]
    public Vector3 Wind { get; init; }

    [Description("How quickly the flow settles to the wind")]
    public Followed<Frequency> Drag { get; init; }

    [Description("Pull in meters a second squared, which also states which way is down")]
    public Vector3 Gravity { get; init; } = new(0f, 0f, -9.81f);

    [Description("How strongly weight lifts hot matter and sinks laden matter, over its true weight")]
    public float Buoyancy { get; init; } = 1f;

    [Description("Spread of heat, gas and smoke")]
    public KinematicViscosity Diffusivity { get; init; }

    [Description("Spin given back to vortices the grid blurs")]
    public Followed<Frequency> Confinement { get; init; }

    [Description("Share of the blur of each step that is measured and removed")]
    [Range(0d, 1d)] public float Sharpness { get; init; } = 1f;

    [Description("How quickly heat, fuel, smoke and burned gas are lost, and smoke goes back to its own color")]
    public MatterRates Fading { get; init; } = new();

    [Description("Omit for a flow that carries and never burns")]
    public Option<Fuel> Fuel { get; init; }

    public Seq<FluidSource> Sources { get; init; }

    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Kept to be read though nothing in the scene needs it: burning, heat, color, age, vorticity, divergence or motion. A flow goes on keeping what it has once kept")]
    public Seq<FluidQuantity> Tracked { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer) {
        nint fluid = StatedNumber.Place<simulation_fluid_scene>(nameof(simulation_fluid_scene.fluid));
        StatedNumber drag = Drag.Stated<simulation_fluid_parameters>(nameof(simulation_fluid_parameters.drag), 1u, static rate => new((float)rate.PerSecond), fluid);
        StatedNumber confinement = Confinement.Stated<simulation_fluid_parameters>(nameof(simulation_fluid_parameters.confinement), 1u, static rate => new((float)rate.PerSecond), fluid);
        (simulation_matter_rates fading, Seq<FieldPart.Following> lost) = Fading.Stated(fluid + StatedNumber.Place<simulation_fluid_parameters>(nameof(simulation_fluid_parameters.fading)));
        (simulation_fuel fuel, Seq<FieldPart.Following> burned) = Fuel.Map(static fuel => fuel.Stated()).IfNone((default, []));
        Seq<(simulation_fluid_source Record, Seq<FieldPart.Following> Follows)> sources = Sources.Map(source => source.Stated(Medium)).Strict();
        return BoundFields.Of(renderer, Sources.Map(static source => source.Shape) + Bodies.Map(static body => body.Shape),
            new FollowedRow(0, 0, drag.Follows + confinement.Follows + lost + StatedNumber.Within<simulation_fluid_scene>(nameof(simulation_fluid_scene.fuel), burned)).Cons(
                FollowedRow.Of<simulation_fluid_scene, (simulation_fluid_source Record, Seq<FieldPart.Following> Follows)>(nameof(simulation_fluid_scene.sources), sources, static source => source.Follows)
                + FollowedRow.Of<simulation_fluid_scene, SimulationBody>(nameof(simulation_fluid_scene.bodies), Bodies, static body => body.Follows)))
            .Map(fields => {
                simulation_fluid_source[] given = [.. Sources.Zip(sources, (source, stated) => stated.Record with { shape = source.Shape.Record(fields) })];
                simulation_body[] standing = [.. Bodies.Map(body => body.Record(fields))];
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
                        follows = fields.Stated(pins),
                    },
                }));
            });
    }
}

public enum PressureSolver {
    [Description("The transform where no wall stands in the flow and all of it is about as heavy, multigrid elsewhere")] Automatic = (int)simulation_solver.automatic,
    Multigrid = (int)simulation_solver.multigrid,
    [Description("Exact, for a box without walls. It moves hot and cold matter alike")] Transform = (int)simulation_solver.transform,
}

public sealed record FluidResolution([property: Description("Side of a velocity cell. An axis shorter than one cell is flat")] UnitsNet.Length Cell) {
    [Description("Cells of what the flow carries along one velocity cell")]
    [Range(1, 8)] public uint Refinement { get; init; } = 1u;

    [Description("Most cells matter crosses in one step")]
    [Range(0.1d, 10d)] public float Courant { get; init; } = 2f;

    [Description("Most steps one frame is divided into")]
    [Range(1, 256)] public uint Steps { get; init; } = 8u;

    [Description("Multigrid cycles that solve the pressure of one step")]
    [Range(1, 32)] public uint Cycles { get; init; } = 4u;

    public PressureSolver Solver { get; init; }

    internal simulation_resolution Record => new() { cell = (float)Cell.Meters, refinement = Refinement, courant = Courant, steps = Steps, cycles = Cycles, solver = (simulation_solver)Solver };
}
