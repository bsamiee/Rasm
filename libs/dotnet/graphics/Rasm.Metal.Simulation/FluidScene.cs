using System.ComponentModel;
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

[Description("What fills a box at rest and stands outside its open sides, or what particles fly through")]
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
        StatedNumber heat = (Temperature == default ? otherwise : Temperature).Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.temperature), 1u, static held => new((float)held.Kelvins));
        StatedNumber fuel = Fuel.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.fuel), 1u, static share => new(share));
        StatedNumber smoke = Smoke.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.smoke), 1u, static held => new((float)held.KilogramsPerCubicMeter));
        StatedNumber products = Products.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.products), 1u, static share => new(share));
        StatedNumber color = Color.Stated(within + Field.Offset(static (ref simulation_matter row) => ref row.color), 3u, static held => new(held, 0f));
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

        [Description("A burner whose flame stands so high on average over a round bed so wide, after Heskestad (1983). Its tongues reach higher")]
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

[Description("Place that feeds, heats, stains, clears or pushes a flow")]
public sealed record FluidSource(SimulationShape Shape) {
    [Description("Omit for a source that only moves what is there")]
    public Option<FluidSupply> Supply { get; init; }

    [Description("Share of the second fluid where this source flows in")]
    public Followed<float> Fraction { get; init; }

    [Description("Rate at which this source replaces the mixture")]
    public Followed<Frequency> Replacement { get; init; }

    [Description("Velocity the flow inside the source reaches, in meters a second")]
    public Followed<Vector3> Velocity { get; init; }

    [Description("How the stream slows at the rim and breaks into eddies as it leaves the source")]
    public Mouth Mouth { get; init; } = Mouth.Default;

    [Description("How quickly it reaches that velocity. Zero leaves the motion alone")]
    public Followed<Frequency> Push { get; init; }

    [Description("Force on what lies inside, in newtons for each cubic meter")]
    public Followed<Vector3> Force { get; init; }

    [Description("Volume added for each volume of the source and second")]
    public Followed<Frequency> Expansion { get; init; }

    public NodaTime.Duration Start { get; init; }

    [Description("Omit for a source that never stops")]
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

[Description("Smoke, fire, wind or ink in water: what fills the box, what flows into it and what stands in the way")]
public sealed record FluidScene {
    [Description("Moist gas marked by the smoke concentration. The drops it forms give up heat and lift the plume")]
    public Steam Vapor { get; init; } = Steam.Default;

    public Mixture Mixture { get; init; } = Mixture.Single;

    public AmbientFluid Medium { get; init; } = AmbientFluid.Air;

    [Description("Travel of the medium outside open sides, in meters a second. The velocity of a weather's wind at the height of a chimney gives the wind of that weather")]
    public Vector3 Wind { get; init; }

    [Description("Air whose warmth and wind change with height, up against gravity. They rise. The flow starts in it, it comes in at open sides, and its wind adds to that outside. A temperature of the flow is then the one matter has once brought down to the ground. None for air alike at every height")]
    public Seq<AirLevel> Levels { get; init; }

    [Description("Height of the lowest point of the box over the first of those levels")]
    public UnitsNet.Length Elevation { get; init; }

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

    [Description("Time between fresh parcel origins. Zero takes one second")]
    public NodaTime.Duration Renewal { get; init; }

    [Description("Additional quantities kept for reading. Tracking Origin also keeps Alternate, renewed half a period later. A flow goes on keeping what it has once kept")]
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

public sealed record FluidResolution([property: Description("Side of a velocity cell. An axis shorter than one cell is flat")] UnitsNet.Length Cell) {
    [Description("Cells of what the flow carries along one velocity cell")]
    [Range(1, NativeMethods.simulation_most_refinement)] public uint Refinement { get; init; } = 1u;

    [Description("Most cells matter crosses in one step")]
    [Range(0.1d, 10d)] public float Courant { get; init; } = 2f;

    [Description("Most steps one frame is divided into")]
    [Range(1, NativeMethods.simulation_most_steps)] public uint Steps { get; init; } = 8u;

    [Description("Multigrid cycles that solve the pressure of one step")]
    [Range(1, NativeMethods.simulation_most_cycles)] public uint Cycles { get; init; } = 4u;

    public PressureSolver Solver { get; init; }

    public FluidScheme Scheme { get; init; }

    [Description("Relative heat, matter fraction or motion in cells per frame that keeps a block awake. Zero keeps the full box.")]
    [Range(0d, 1d)] public float Sleep { get; init; }

    internal simulation_resolution Record => new() { cell = (float)Cell.Meters, refinement = Refinement, courant = Courant, steps = Steps, cycles = Cycles, solver = Solver, scheme = Scheme, sleep = Sleep };
}
