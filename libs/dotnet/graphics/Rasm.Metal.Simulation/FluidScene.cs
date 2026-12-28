using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using Rasm.Traversals;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATTER]

[Description("What fills the box at rest and stands outside its open sides")]
public sealed record FluidMedium {
    public static FluidMedium Air { get; } = new();

    public static FluidMedium Water { get; } = new() {
        Density = Density.FromKilogramsPerCubicMeter(998.2), Viscosity = KinematicViscosity.FromSquareMetersPerSecond(1.004e-6), Oxygen = 0f,
        Expansion = CoefficientOfThermalExpansion.FromPerKelvin(2.07e-4),
    };

    public Temperature Temperature { get; init; } = Temperature.FromKelvins(293.15);

    public Density Density { get; init; } = Density.FromKilogramsPerCubicMeter(1.204);

    public KinematicViscosity Viscosity { get; init; } = KinematicViscosity.FromSquareMetersPerSecond(1.516e-5);

    [Description("Mass share of oxygen")]
    [Range(0d, 1d)] public float Oxygen { get; init; } = 0.232f;

    [Description("Share its volume grows by for each kelvin. Zero for a gas, which grows as its absolute temperature does")]
    public CoefficientOfThermalExpansion Expansion { get; init; }

    internal simulation_air Record
        => new() { temperature = (float)Temperature.Kelvins, density = (float)Density.KilogramsPerCubicMeter, oxygen = Oxygen, expansion = (float)Expansion.PerKelvin };
}

[Description("What a flow carries")]
public sealed record FluidMatter {
    [Description("Omit for that of the medium")]
    public Option<Temperature> Temperature { get; init; }

    [Description("Mass share of the gas that can still burn")]
    [Range(0d, 1d)] public float Fuel { get; init; }

    [Description("Mass of smoke, dust or dye in a cubic meter")]
    public Density Smoke { get; init; }

    [Description("Mass share of the gas that has burned, which takes the place of oxygen")]
    [Range(0d, 1d)] public float Products { get; init; }

    [Description("Color of the smoke in linear light. 1 leaves it as it is drawn")]
    public Vector3 Color { get; init; } = Vector3.One;

    internal simulation_matter Record(FluidMedium medium)
        => new() {
            temperature = (float)Temperature.IfNone(medium.Temperature).Kelvins, fuel = Fuel, smoke = (float)Smoke.KilogramsPerCubicMeter, products = Products, color = Color,
        };
}

[Description("How quickly each thing a flow carries changes. Zero leaves it alone")]
public sealed record FluidRates {
    public Frequency Temperature { get; init; }
    public Frequency Fuel { get; init; }
    public Frequency Smoke { get; init; }
    public Frequency Products { get; init; }

    [Description("How quickly smoke that already stands there changes color")]
    public Frequency Color { get; init; }

    [Description("One rate for all the matter, which leaves the color of standing smoke alone")]
    public static FluidRates Alike(Frequency rate) => new() { Temperature = rate, Fuel = rate, Smoke = rate, Products = rate };

    internal simulation_matter_rates Record
        => new() {
            temperature = (float)Temperature.PerSecond, fuel = (float)Fuel.PerSecond, smoke = (float)Smoke.PerSecond, products = (float)Products.PerSecond, color = (float)Color.PerSecond,
        };
}

public sealed record FluidFuel {
    public static FluidFuel Methane { get; } = new();

    [Description("Heat one kilogram releases")]
    public SpecificEnergy Heat { get; init; } = SpecificEnergy.FromJoulesPerKilogram(5e7);

    [Description("Heat that warms one kilogram of the hot gas by one kelvin")]
    public SpecificEntropy HeatCapacity { get; init; } = SpecificEntropy.FromJoulesPerKilogramKelvin(1200);

    [Description("Mass of oxygen one mass of fuel burns with")]
    [Range(0d, 20d)] public float Oxygen { get; init; } = 4f;

    [Description("Temperature at which the mixture burns freely")]
    public Temperature Ignition { get; init; } = Temperature.FromKelvins(810);

    [Description("How sharply burning stops below ignition")]
    public Temperature Activation { get; init; } = Temperature.FromKelvins(9000);

    [Description("How quickly mixed fuel and oxygen burn")]
    public Frequency Rate { get; init; } = Frequency.FromPerSecond(200);

    [Description("Time fuel and air that lie unevenly in a cell take to mix, over the turn of an eddy as wide as the cell. It keeps a flame as tall on coarse cells as on fine ones. 0 burns them as they meet")]
    [Range(0d, 10d)] public float Mixing { get; init; } = 1f;

    [Description("Weight of the fuel gas over that of air. 0 for as heavy as air")]
    [Range(0d, 20d)] public float Weight { get; init; } = 0.55f;

    [Description("Share of unburned hot fuel that can turn to soot")]
    [Range(0d, 1d)] public float SootYield { get; init; } = 0.02f;

    [Description("How quickly soot forms in hot fuel")]
    public Frequency SootGrowth { get; init; } = Frequency.FromPerSecond(20);

    [Description("How quickly oxygen burns hot soot away")]
    public Frequency SootBurning { get; init; } = Frequency.FromPerSecond(10);

    [Description("Heat radiated by the gas without soot")]
    public ReciprocalLength GasAbsorption { get; init; } = ReciprocalLength.FromInverseMeters(0.5);

    internal simulation_fuel Record
        => new() {
            heat = (float)Heat.JoulesPerKilogram, heat_capacity = (float)HeatCapacity.JoulesPerKilogramKelvin, oxygen = Oxygen, ignition = (float)Ignition.Kelvins,
            activation = (float)Activation.Kelvins, rate = (float)Rate.PerSecond, soot_yield = SootYield, soot_growth = (float)SootGrowth.PerSecond,
            soot_burning = (float)SootBurning.PerSecond, gas_absorption = (float)GasAbsorption.InverseMeters, mixing = Mixing, weight = Weight,
        };
}

// --- [SOURCES]

public closed record FluidSupply {
    [Description("What lies inside turns into this matter, each part of it at its rate")]
    public sealed record Toward(FluidMatter Matter, FluidRates Rates) : FluidSupply;

    [Description("What lies inside gains this much every second")]
    public sealed record Added : FluidSupply {
        public TemperatureChangeRate Heating { get; init; }

        [Description("Mass share of fuel gained each second")]
        public Frequency Fuel { get; init; }

        [Description("Smoke a cubic meter gains each second")]
        public Density Smoke { get; init; }

        [Description("Mass share of burned gas gained each second")]
        public Frequency Products { get; init; }

        [Description("Color of the smoke in linear light. 1 leaves it as it is drawn")]
        public Vector3 Color { get; init; } = Vector3.One;
    }

    internal simulation_fluid_source Stated(simulation_fluid_source source, FluidMedium medium)
        => this switch {
            Toward { Matter: var matter, Rates: var rates } => source with { matter = matter.Record(medium), rates = rates.Record, supply = simulation_supply.toward },
            Added given => source with {
                matter = new simulation_matter {
                    temperature = (float)given.Heating.DegreesCelsiusPerSecond, fuel = (float)given.Fuel.PerSecond, smoke = (float)given.Smoke.KilogramsPerCubicMeter,
                    products = (float)given.Products.PerSecond, color = given.Color,
                },
                rates = new simulation_matter_rates { temperature = 1f, fuel = 1f, smoke = given.Smoke > Density.Zero ? 1f : 0f, products = 1f },
                supply = simulation_supply.added,
            },
        };
}

[Description("Patches in which a source comes and goes")]
public sealed record SourcePatches(UnitsNet.Length Size, NodaTime.Duration Life) {
    [Description("Share of the source that comes and goes")]
    [Range(0d, 1d)] public float Share { get; init; } = 1f;

    public uint Seed { get; init; }
}

[Description("Place that feeds, heats, stains, clears or pushes a flow")]
public sealed record FluidSource(SimulationShape Shape) {
    [Description("Omit for a source that only moves what is there")]
    public Option<FluidSupply> Supply { get; init; }

    [Description("Velocity the flow inside the source reaches, in meters a second")]
    public Vector3 Velocity { get; init; }

    [Description("How quickly it reaches that velocity. Zero leaves the motion alone")]
    public Frequency Push { get; init; }

    [Description("Force on what lies inside, in newtons for each cubic meter")]
    public Vector3 Force { get; init; }

    [Description("Volume added for each volume of the source and second")]
    public Frequency Expansion { get; init; }

    public NodaTime.Duration Start { get; init; }

    [Description("Omit for a source that never stops")]
    public Option<NodaTime.Duration> End { get; init; }

    public Option<SourcePatches> Patches { get; init; }

    internal IO<(simulation_fluid_source Record, Option<IMTLTexture> Field)> Bound(MetalRenderer renderer, Vector3 origin, FluidMedium medium)
        => Shape.Bound(renderer, origin).Map(shape => {
            simulation_fluid_source moved = new() {
                shape = shape.Record, matter = new simulation_matter { color = Vector3.One }, velocity = Velocity, push = (float)Push.PerSecond, force = Force, expansion = (float)Expansion.PerSecond,
                active = new Vector2((float)Start.TotalSeconds, End.Map(static end => (float)end.TotalSeconds).IfNone(float.PositiveInfinity)),
                variation = Patches.Map(static patches => patches.Share).IfNone(0f), patch = Patches.Map(static patches => (float)patches.Size.Meters).IfNone(0f),
                patch_life = Patches.Map(static patches => (float)patches.Life.TotalSeconds).IfNone(0f), seed = Patches.Map(static patches => patches.Seed).IfNone(0u),
            };
            return (Supply.Map(supply => supply.Stated(moved, medium)).IfNone(moved), shape.Field);
        });
}

// --- [SCENE]

public enum FluidQuantity {
    [Description("Meters a second in three channels, each on the lower face of its cell")] Velocity = (int)simulation_quantity.velocity,
    [Description("Pascals above the matter at rest")] Pressure = (int)simulation_quantity.pressure,
    [Description("Kelvins")] Temperature = (int)simulation_quantity.temperature,
    [Description("Mass share of the gas that can still burn")] Fuel = (int)simulation_quantity.fuel,
    [Description("Kilograms of smoke, dust or dye in a cubic meter")] Smoke = (int)simulation_quantity.smoke,
    [Description("Mass share of the gas that has burned")] Products = (int)simulation_quantity.products,
    [Description("Kilograms of fuel burned in a cubic meter each second, for a flow with fuel")] Burning = (int)simulation_quantity.burning,
    [Description("Watts of burning in a cubic meter, for a flow with fuel")] Heat = (int)simulation_quantity.heat,
    [Description("Color of the smoke, for a flow that dyes or tracks it")] Color = (int)simulation_quantity.color,
    [Description("Mean seconds since the smoke was given, for a flow that tracks it")] Age = (int)simulation_quantity.age,
    [Description("Share of each cell no wall fills, for a flow with something standing in it")] Openness = (int)simulation_quantity.openness,
}

public sealed record FluidScene {
    public FluidMedium Medium { get; init; } = FluidMedium.Air;

    [Description("Travel of the medium outside open sides, in meters a second")]
    public Vector3 Wind { get; init; }

    [Description("How quickly the flow settles to the wind")]
    public Frequency Drag { get; init; }

    [Description("Pull in meters a second squared, which also states which way is down")]
    public Vector3 Gravity { get; init; } = new(0f, 0f, -9.81f);

    [Description("How strongly weight lifts hot matter and sinks laden matter, over its true weight")]
    public float Buoyancy { get; init; } = 1f;

    [Description("Spread of heat, gas and smoke")]
    public KinematicViscosity Diffusivity { get; init; }

    [Description("Spin given back to vortices the grid blurs")]
    public Frequency Confinement { get; init; }

    [Description("Strength of eddies stirred into the flow")]
    public Acceleration Turbulence { get; init; }

    public UnitsNet.Length Eddy { get; init; } = UnitsNet.Length.FromCentimeters(10);

    public NodaTime.Duration EddyLife { get; init; } = NodaTime.Duration.FromSeconds(1);

    [Description("Share of the blur of each step that is measured and removed")]
    [Range(0d, 1d)] public float Sharpness { get; init; } = 1f;

    [Description("How quickly heat, fuel, smoke and burned gas are lost, and smoke goes back to its own color")]
    public FluidRates Fading { get; init; } = new();

    [Description("Omit for a flow that carries and never burns")]
    public Option<FluidFuel> Fuel { get; init; }

    public Seq<FluidSource> Sources { get; init; }

    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Force across the whole box in newtons for each cubic meter, in the first three channels")]
    public Option<FieldSource> Force { get; init; }

    [Description("Kept to be read though no source needs it: the color or the age of the smoke")]
    public Seq<FluidQuantity> Tracked { get; init; }

    public uint Seed { get; init; }

    internal IO<BoundFluidScene> Bound(MetalRenderer renderer, Vector3 origin)
        => from sources in Sources.MapM(source => source.Bound(renderer, origin, Medium))
           from bodies in Bodies.MapM(body => body.Bound(renderer, origin))
           from force in Force.Match(Some: field => field.Bound(renderer).Map(static texture => Some(texture)), None: static () => IO.pure(Option<IMTLTexture>.None))
           select new BoundFluidScene(
               new simulation_fluid_scene { fluid = Parameters, air = Medium.Record, tracked = Tracked.Fold(0u, static (kept, quantity) => kept | (1u << (int)quantity)), passing = Passing ? 1u : 0u },
               [.. sources.Map(static source => source.Record)], [.. bodies.Map(static body => body.Record)], Fuel.Map(static fuel => fuel.Record), force,
               (sources.Map(static source => source.Field) + bodies.Map(static body => body.Field)).Somes().Strict());

    private bool Passing
        => Sources.Exists(static source => source.Shape.Passing) || Bodies.Exists(static body => body.Shape.Passing) || Force.Exists(static force => force.Passing);

    private simulation_fluid_parameters Parameters
        => new() {
            gravity = Gravity, buoyancy = Buoyancy, wind = Wind, drag = (float)Drag.PerSecond, fading = Fading.Record, viscosity = (float)Medium.Viscosity.SquareMetersPerSecond,
            diffusivity = (float)Diffusivity.SquareMetersPerSecond, confinement = (float)Confinement.PerSecond, turbulence = (float)Turbulence.MetersPerSecondSquared,
            eddy = (float)Eddy.Meters, eddy_life = (float)EddyLife.TotalSeconds, sharpness = Sharpness, seed = Seed,
        };
}

internal sealed unsafe record BoundFluidScene(
    simulation_fluid_scene Record, simulation_fluid_source[] Sources, simulation_body[] Bodies, Option<simulation_fuel> Fuel, Option<IMTLTexture> Force, Seq<IMTLTexture> Fields) {
    internal delegate scheduling_status SceneCall(simulation_fluid_scene* scene);

    internal scheduling_status Stated(SceneCall call) {
        simulation_fuel burning = Fuel.IfNone(default(simulation_fuel));
        fixed (simulation_fluid_source* feeding = Sources)
        fixed (simulation_body* standing = Bodies) {
            simulation_fluid_scene stated = Record with {
                sources = feeding,
                source_count = (nuint)Sources.Length,
                bodies = standing,
                body_count = (nuint)Bodies.Length,
                fuel = Fuel.IsSome ? &burning : null,
                force = SimulationLibrary.Pointer(Force),
            };
            scheduling_status status = call(&stated);
            GC.KeepAlive(this);
            return status;
        }
    }
}
