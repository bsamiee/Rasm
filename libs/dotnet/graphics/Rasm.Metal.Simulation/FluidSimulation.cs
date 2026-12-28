using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Textures;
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

    public UnitsNet.Temperature Temperature { get; init; } = UnitsNet.Temperature.FromKelvins(293.15);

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
    public Followed<UnitsNet.Temperature> Temperature { get; init; }

    [Description("Mass share of the gas that can still burn")]
    public Followed<float> Fuel { get; init; }

    [Description("Mass of smoke, dust or dye in a cubic meter")]
    public Followed<Density> Smoke { get; init; }

    [Description("Mass share of the gas that has burned, which takes the place of oxygen")]
    public Followed<float> Products { get; init; }

    [Description("Color of the smoke in linear light. 1 leaves it as it is drawn. A picture that Each channel follows gives its own colors")]
    public Followed<Vector3> Color { get; init; }

    internal (simulation_matter Record, Seq<FollowedNumber> Follows, bool Smokes) Stated(nint matter, UnitsNet.Temperature otherwise) {
        StatedNumber heat = Temperature.Stated(matter + FollowedNumbers.Place<simulation_matter>(nameof(simulation_matter.temperature)), 1u,
            static held => new Vector4((float)held.Kelvins), new Vector4((float)otherwise.Kelvins));
        StatedNumber fuel = Fuel.Stated(matter + FollowedNumbers.Place<simulation_matter>(nameof(simulation_matter.fuel)), 1u, static share => new Vector4(share));
        StatedNumber smoke = Smoke.Stated(matter + FollowedNumbers.Place<simulation_matter>(nameof(simulation_matter.smoke)), 1u,
            static held => new Vector4((float)held.KilogramsPerCubicMeter));
        StatedNumber products = Products.Stated(matter + FollowedNumbers.Place<simulation_matter>(nameof(simulation_matter.products)), 1u, static share => new Vector4(share));
        StatedNumber color = Color.Stated(matter + FollowedNumbers.Place<simulation_matter>(nameof(simulation_matter.color)), 3u, static held => new Vector4(held, 0f), Vector4.One);
        return (new simulation_matter { temperature = heat.Value.X, fuel = fuel.Value.X, smoke = smoke.Value.X, products = products.Value.X, color = color.Value.AsVector3() },
            heat.Follows + fuel.Follows + smoke.Follows + products.Follows + color.Follows, smoke.Gives);
    }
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
    public UnitsNet.Temperature Ignition { get; init; } = UnitsNet.Temperature.FromKelvins(810);

    [Description("How sharply burning stops below ignition")]
    public UnitsNet.Temperature Activation { get; init; } = UnitsNet.Temperature.FromKelvins(9000);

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

public closed record FluidSupply(FluidMatter Matter) {
    [Description("What lies inside turns into this matter, each part of it at its rate")]
    public sealed record Toward(FluidMatter Matter, FluidRates Rates) : FluidSupply(Matter);

    [Description("What lies inside gains this matter every second. The temperature is a rise in kelvins, none where it is left out")]
    public sealed record Added(FluidMatter Matter) : FluidSupply(Matter);

    [Description("The whole shape gives so much every second, whatever its size, as a burner or a chimney is measured. What a mask and the walls leave of the shape gives all of it. "
        + "The matter states shares of these flows, the color of the smoke, and a rise in kelvins a second")]
    public sealed record Total(MassFlow Fuel = default, MassFlow Smoke = default, MassFlow Products = default)
        : FluidSupply(new FluidMatter { Fuel = 1f, Smoke = Density.FromKilogramsPerCubicMeter(1), Products = 1f }) {
        [Description("A burner of so much power")]
        public static Total Burner(Power power, FluidFuel fuel) => new(Fuel: MassFlow.FromKilogramsPerSecond(power.Watts / fuel.Heat.JoulesPerKilogram));
    }

    internal (simulation_fluid_source Record, Seq<FollowedNumber> Follows) Stated(simulation_fluid_source source, FluidMedium medium) {
        (simulation_matter matter, Seq<FollowedNumber> follows, bool smokes) = Matter.Stated(
            FollowedNumbers.Place<simulation_fluid_source>(nameof(simulation_fluid_source.matter)), this is Toward ? medium.Temperature : UnitsNet.Temperature.FromKelvins(0));
        simulation_fluid_source given = source with { matter = matter };
        return (this switch {
            Toward { Rates: var rates } => given with { rates = rates.Record, supply = simulation_supply.toward },
            Added => given with { rates = new simulation_matter_rates { temperature = 1f, fuel = 1f, smoke = smokes ? 1f : 0f, products = 1f }, supply = simulation_supply.added },
            Total total => given with {
                rates = new simulation_matter_rates {
                    temperature = 1f, fuel = (float)total.Fuel.KilogramsPerSecond, smoke = (float)total.Smoke.KilogramsPerSecond, products = (float)total.Products.KilogramsPerSecond,
                },
                supply = simulation_supply.total,
            },
        }, follows);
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

    internal (simulation_fluid_source Record, Seq<FollowedNumber> Follows) Stated(FluidMedium medium) {
        StatedNumber velocity = Velocity.Stated(FollowedNumbers.Place<simulation_fluid_source>(nameof(simulation_fluid_source.velocity)), 3u, static way => new Vector4(way, 0f));
        StatedNumber push = Push.Stated(FollowedNumbers.Place<simulation_fluid_source>(nameof(simulation_fluid_source.push)), 1u, static rate => new Vector4((float)rate.PerSecond));
        StatedNumber force = Force.Stated(FollowedNumbers.Place<simulation_fluid_source>(nameof(simulation_fluid_source.force)), 3u, static held => new Vector4(held, 0f));
        StatedNumber expansion = Expansion.Stated(
            FollowedNumbers.Place<simulation_fluid_source>(nameof(simulation_fluid_source.expansion)), 1u, static rate => new Vector4((float)rate.PerSecond));
        simulation_fluid_source moved = new() {
            matter = new simulation_matter { color = Vector3.One }, velocity = velocity.Value.AsVector3(), push = push.Value.X, force = force.Value.AsVector3(), expansion = expansion.Value.X,
            active = new Vector2((float)Start.TotalSeconds, End.Map(static end => (float)end.TotalSeconds).IfNone(float.PositiveInfinity)),
        };
        (simulation_fluid_source record, Seq<FollowedNumber> supplied) = Supply.Map(supply => supply.Stated(moved, medium)).IfNone((moved, []));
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
    [Description("Kilograms of fuel burned in a cubic meter each second")] Burning = (int)simulation_quantity.burning,
    [Description("Watts of burning in a cubic meter")] Heat = (int)simulation_quantity.heat,
    [Description("Color of the smoke, for a flow that has dyed or tracked it")] Color = (int)simulation_quantity.color,
    [Description("Mean seconds since the smoke was given, for a flow that has tracked it")] Age = (int)simulation_quantity.age,
    [Description("Share of each cell no wall fills, for a flow that has had something standing in it")] Openness = (int)simulation_quantity.openness,
    [Description("Twice the rate at which the flow turns about each axis, then its length, for a flow that tracks it")] Vorticity = (int)simulation_quantity.vorticity,
    [Description("Volume that leaves each volume in a second, for a flow that tracks it")] Divergence = (int)simulation_quantity.divergence,
    [Description("Meters a second at the middle of each cell, for a flow that tracks it")] Motion = (int)simulation_quantity.motion,
}

public sealed record FluidScene {
    public FluidMedium Medium { get; init; } = FluidMedium.Air;

    [Description("Travel of the medium outside open sides, in meters a second")]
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
    public FluidRates Fading { get; init; } = new();

    [Description("Omit for a flow that carries and never burns")]
    public Option<FluidFuel> Fuel { get; init; }

    public Seq<FluidSource> Sources { get; init; }

    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Kept to be read though no source needs it: color, age, vorticity, divergence or motion")]
    public Seq<FluidQuantity> Tracked { get; init; }

    internal IO<BoundFluidScene> Bound(MetalRenderer renderer) {
        StatedNumber drag = Drag.Stated(Number(nameof(simulation_fluid_parameters.drag)), 1u, static rate => new Vector4((float)rate.PerSecond));
        StatedNumber confinement = Confinement.Stated(Number(nameof(simulation_fluid_parameters.confinement)), 1u, static rate => new Vector4((float)rate.PerSecond));
        Seq<(simulation_fluid_source Record, Seq<FollowedNumber> Follows)> sources = Sources.Map(source => source.Stated(Medium)).Strict();
        Seq<FollowedRow> rows = new FollowedRow(0, 0, drag.Follows + confinement.Follows).Cons(
            sources.Map(static (source, row) => new FollowedRow(FollowedNumbers.List<simulation_fluid_scene>(nameof(simulation_fluid_scene.sources)), row, source.Follows))
            + Bodies.Map(static (body, row) => new FollowedRow(FollowedNumbers.List<simulation_fluid_scene>(nameof(simulation_fluid_scene.bodies)), row, body.Follows)));
        return BoundFields.Of(renderer, Sources.Choose(static source => source.Shape.Field) + Bodies.Choose(static body => body.Shape.Field), rows)
            .Map(fields => new BoundFluidScene(
                new simulation_fluid_scene {
                    fuel = Fuel.Map(static fuel => fuel.Record).IfNone(default(simulation_fuel)),
                    air = Medium.Record, tracked = Tracked.Fold(0u, static (kept, quantity) => kept | (1u << (int)quantity)), passing = fields.Passing ? 1u : 0u,
                    fluid = new simulation_fluid_parameters {
                        gravity = Gravity, buoyancy = Buoyancy, wind = Wind, drag = drag.Value.X, fading = Fading.Record, viscosity = (float)Medium.Viscosity.SquareMetersPerSecond,
                        diffusivity = (float)Diffusivity.SquareMetersPerSecond, confinement = confinement.Value.X, sharpness = Sharpness,
                    },
                },
                [.. Sources.Zip(sources, (source, stated) => stated.Record with { shape = source.Shape.Record(fields) })], [.. Bodies.Map(body => body.Record(fields))], fields));

        static nint Number(string member)
            => FollowedNumbers.Place<simulation_fluid_scene>(nameof(simulation_fluid_scene.fluid)) + FollowedNumbers.Place<simulation_fluid_parameters>(member);
    }
}

internal sealed unsafe record BoundFluidScene(simulation_fluid_scene Record, simulation_fluid_source[] Sources, simulation_body[] Bodies, BoundFields Fields) {
    internal delegate scheduling_status SceneCall(simulation_fluid_scene* scene);

    internal scheduling_status Stated(SceneCall call) {
        using PinnedMemory pins = new();
        simulation_fluid_scene stated = Record with {
            sources = new() { first = pins.Of<simulation_fluid_source>(Sources), count = (uint)Sources.Length },
            bodies = new() { first = pins.Of<simulation_body>(Bodies), count = (uint)Bodies.Length },
            follows = Fields.Stated(pins),
        };
        scheduling_status status = call(&stated);
        GC.KeepAlive(this);
        return status;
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

    internal simulation_resolution Record
        => new() { cell = (float)Cell.Meters, refinement = Refinement, courant = Courant, steps = Steps, cycles = Cycles, solver = (simulation_solver)Solver };
}

[Description("Motion of a flat flow in one frame, as a picture seen from the end of its thin axis. Its texture is whole for as long as the frame is held")]
public sealed record SolvedMotion(IMTLTexture Texture, [property: Description("How a reader takes the vectors of the picture")] motion_field Reading, SimulationFrame Frame) {
    [Description("The motion as a picture of values, to carry another picture along")]
    public Rasm.Imaging.Picture Picture => Rasm.Imaging.Picture.Of(TextureLease.Lent(Texture), new PixelContent.Values());
}

public sealed unsafe class FluidSimulation : SimulationSolver {
    public SimulationDomain Domain { get; }

    private FluidSimulation(MetalRenderer renderer, SimulationLibrary library, nint fluid, SimulationDomain domain)
        : base(renderer, library, fluid, static address => NativeMethods.simulation_fluid_destroy((simulation_fluid*)address)) => Domain = domain;

    internal static IO<FluidSimulation> Of(SimulationWorld world, SimulationLibrary library, SimulationDomain domain, FluidResolution resolution, FluidScene scene)
        => scene.Bound(world.Renderer).Bind(bound => world.Made<simulation_fluid, FluidSimulation>(nameof(FluidSimulation), (native, fluid, error) => bound.Stated(stated => {
            (simulation_domain box, simulation_resolution cells) = (domain.Record, resolution.Record);
            return NativeMethods.simulation_fluid_create(native, &box, &cells, stated, fluid, error);
        }), (renderer, fluid) => new FluidSimulation(renderer, library, fluid, domain)));

    [Description("Holds from the next frame the world solves. Earlier ones keep the scenes they ran with")]
    public IO<Unit> Edit(FluidScene scene)
        => scene.Bound(Renderer).Bind(bound => IO.lift(() => Read(fluid => SimulationLibrary.Called(error =>
            bound.Stated(stated => NativeMethods.simulation_fluid_edit((simulation_fluid*)fluid, stated, error)), nameof(FluidSimulation)))));

    public IO<SolvedVolume> Solved(SimulationFrame frame, FluidQuantity quantity)
        => Solved(frame, quantity, (fluid, instant, volume, error) =>
            NativeMethods.simulation_fluid_field_read((simulation_fluid*)fluid, instant, (simulation_quantity)quantity, volume, error));

    [Description("Motion of a flow one cell deep, for a scene that tracks it")]
    public IO<SolvedMotion> Motion(SimulationFrame frame)
        => IO.lift(() => frame.Read(instant => Read(fluid => {
            motion_field found = default;
            void* texture = null;
            motion_field* motion = &found;
            void** picture = &texture;
            return SimulationLibrary.Called(error => NativeMethods.simulation_fluid_motion_read((simulation_fluid*)fluid, (simulation_frame*)instant, motion, picture, error), FluidQuantity.Motion)
                .Bind(_ => Held((nint)(*picture), FluidQuantity.Motion)).Map(held => new SolvedMotion(held, *motion, frame));
        })));
}
