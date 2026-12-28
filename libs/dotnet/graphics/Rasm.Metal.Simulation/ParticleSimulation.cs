using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FORCES]

[Description("Pull on every particle, which also states which way is down")]
public sealed record ParticleGravity {
    public static ParticleGravity Earth { get; } = new();

    [Description("Acceleration of a free particle in meters a second squared")]
    public Followed<Vector3> Acceleration { get; init; } = new Vector3(0f, 0f, -9.80665f);

    internal (simulation_particle_gravity Record, Seq<FollowedNumber> Follows) Stated() {
        StatedNumber pull = Acceleration.Stated(FollowedNumbers.Place<simulation_particle_gravity>(nameof(simulation_particle_gravity.acceleration)), 3u, static held => new Vector4(held, 0f));
        return (new simulation_particle_gravity { acceleration = pull.Value.AsVector3() }, pull.Follows);
    }
}

[Description("What moves or changes a particle. Pushes add up until a move applies them")]
public readonly union ParticleForce(
    ParticleGravity, ParticleAir, ParticleTurbulence, ParticleAttraction, ParticleFlock, ParticleLimit, ParticleBurning, ParticleHeat, ParticleMove, ParticleCollision, ParticleEnd) {
    internal FollowingRecord Stated
        => this switch {
            ParticleGravity held => FollowingRecord.Of((uint)simulation_particle_force.gravity, held.Stated()),
            ParticleAir held => FollowingRecord.Of((uint)simulation_particle_force.air, held.Stated()),
            ParticleTurbulence held => FollowingRecord.Of((uint)simulation_particle_force.turbulence, held.Stated()),
            ParticleAttraction held => FollowingRecord.Of((uint)simulation_particle_force.attraction, held.Stated()),
            ParticleFlock held => FollowingRecord.Of((uint)simulation_particle_force.flock, held.Stated()),
            ParticleLimit held => FollowingRecord.Of((uint)simulation_particle_force.limit, held.Stated()),
            ParticleBurning held => FollowingRecord.Of((uint)simulation_particle_force.burning, held.Stated()),
            ParticleHeat held => FollowingRecord.Of((uint)simulation_particle_force.heat, held.Stated()),
            ParticleMove held => FollowingRecord.Of((uint)simulation_particle_force.move, held.Stated()),
            ParticleCollision held => FollowingRecord.Of((uint)simulation_particle_force.collision, held.Stated()),
            ParticleEnd held => FollowingRecord.Of((uint)simulation_particle_force.end, held.Stated()),
        };
}

// --- [SOURCES]

public enum ParticleOccasion {
    [Description("As the parent ends, by its age or by a force. One that leaves the box gives none")] Death = (int)simulation_particle_occasion.death,
    [Description("Again and again as the parent lives")] Flight = (int)simulation_particle_occasion.flight,
}

[Description("What gives birth to particles, all of them alike at birth but for the spreads stated")]
public closed record ParticleSource(ParticleBirth Birth) {
    [Description("A shape that lets particles go: a ball, a drawn mask, a moving picture or a volume")]
    public sealed record Emitted(SimulationShape Shape, ParticleEmission Emission, ParticleBirth Birth) : ParticleSource(Birth) {
        [Description("Spreads births evenly over the shape. Off, chance draws each place, which clumps")]
        public bool Even { get; init; } = true;
    }

    [Description("Cells of a box, each of which gives one birth from its middle where the shape is, as the grains a picture crumbles into. A color that follows a picture gives each grain its own")]
    public sealed record Grid(SimulationShape Shape, [property: Description("Side of a cell, near which the box is divided evenly")] UnitsNet.Length Width, ParticleBirth Birth) : ParticleSource(Birth) {
        [Description("Time at which a cell lets its grain go. Following a picture of arrival, a distance or a noise, grains come loose as it passes")]
        public Followed<NodaTime.Duration> Moment { get; init; } = NodaTime.Duration.Zero;
    }

    [Description("Particles of other sources, named by their place in the design from 0. Children can have children")]
    public sealed record Children(Seq<int> Parents, ParticleBirth Birth) : ParticleSource(Birth) {
        public ParticleOccasion Occasion { get; init; }

        [Description("Children at each occasion")]
        [Range(0, 65535)] public uint Count { get; init; } = 20u;

        [Description("Time between two occasions in flight")]
        public NodaTime.Duration Every { get; init; } = NodaTime.Duration.FromSeconds(0.05d);

        [Description("Share of the velocity of the parent they start with")]
        [Range(-1d, 1d)] public float Inherited { get; init; } = 0.5f;
    }

    [Description("Another set of births")]
    public uint Seed { get; init; }

    internal unsafe FollowingRecord Stated {
        get {
            (simulation_particle_birth birth, Seq<FollowedNumber> follows) = Birth.Stated();
            return this switch {
                Emitted source => new FollowingRecord(
                    (uint)simulation_particle_origin.shape, Within<simulation_particle_shape_source>(nameof(simulation_particle_shape_source.birth)),
                    (fields, pins) => (nint)pins.Of<simulation_particle_shape_source>(new[] {
                        new simulation_particle_shape_source { shape = source.Shape.Record(fields), emission = source.Emission.Parameters(), birth = birth, even = source.Even ? 1u : 0u, seed = Seed },
                    })),
                Grid source => Crumbling(source),
                Children source => FollowingRecord.Of((uint)simulation_particle_origin.child, (new simulation_particle_child_source {
                    parents = source.Parents.Fold(0u, static (held, parent) => held | (1u << parent)), occasion = (simulation_particle_occasion)source.Occasion, count = source.Count,
                    every = (float)source.Every.TotalSeconds, inherited = source.Inherited, seed = Seed, birth = birth,
                }, Within<simulation_particle_child_source>(nameof(simulation_particle_child_source.birth)))),
            };

            FollowingRecord Crumbling(Grid source) {
                StatedNumber moment = source.Moment.Stated(
                    FollowedNumbers.Place<simulation_particle_grid_source>(nameof(simulation_particle_grid_source.moment)), 1u, static held => new((float)held.TotalSeconds));
                return new((uint)simulation_particle_origin.grid, Within<simulation_particle_grid_source>(nameof(simulation_particle_grid_source.birth)) + moment.Follows,
                    (fields, pins) => (nint)pins.Of<simulation_particle_grid_source>(new[] {
                        new simulation_particle_grid_source { shape = source.Shape.Record(fields), width = (float)source.Width.Meters, moment = moment.Value.X, birth = birth, seed = Seed },
                    }));
            }

            Seq<FollowedNumber> Within<TRecord>(string member) where TRecord : unmanaged
                => follows.Map(number => number with { Offset = number.Offset + (int)FollowedNumbers.Place<TRecord>(member) }).Strict();
        }
    }

    internal Option<SimulationField> Field => this switch { Emitted { Shape.Field: var field } => field, Grid { Shape.Field: var field } => field, Children => None };
}

// --- [DESIGN]

public enum ParticleOverflow {
    [Description("Births wait until others have ended. Children and the cells of a grid have none to wait for and are dropped")] Wait = (int)simulation_particle_overflow.wait,
    [Description("Births without room never happen")] Drop = (int)simulation_particle_overflow.drop,
    [Description("The oldest end to make room")] Oldest = (int)simulation_particle_overflow.oldest,
}

[Description("Box particles live in, or a fluid of the same world whose air carries them, whose bodies stop them and whose box they take")]
public readonly union ParticleSpace(SimulationDomain, FluidSimulation) {
    internal SimulationDomain Domain => this switch { SimulationDomain domain => domain, FluidSimulation fluid => fluid.Domain };

    internal Option<FluidSimulation> Fluid => this is FluidSimulation fluid ? Some(fluid) : None;
}

[Description("What gives birth to particles and what moves, burns and ends them")]
public sealed record ParticleDesign {
    [Description("Glowing iron from a grinder that burns in the air, falls and bounces")]
    public static ParticleDesign Sparks { get; } = new() {
        Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, UnitsNet.Length.FromMillimeters(4)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(1500) }, ParticleBirth.Spark)],
        Forces = [ParticleGravity.Earth, ParticleAir.Still, ParticleBurning.Iron, ParticleHeat.Iron, ParticleMove.Plain, ParticleCollision.Ground],
    };

    [Description("Char that rises from a fire on its warm air and burns out")]
    public static ParticleDesign Embers { get; } = new() {
        Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, UnitsNet.Length.FromCentimeters(15)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(60) }, ParticleBirth.Ember)],
        Forces = [
            ParticleGravity.Earth, ParticleAir.Still with { WindZ = UnitsNet.Speed.FromMetersPerSecond(1.6) }, ParticleTurbulence.Breeze, ParticleBurning.Char, ParticleHeat.Char, ParticleMove.Plain,
            new ParticleEnd { When = new Following<float>(new SimulationField.Particle(ParticleQuantity.Temperature)) { Points = [(500f, 1f), (650f, 0f)] } },
        ],
    };

    [Description("Fine dust that hangs in the air of a room")]
    public static ParticleDesign Dust { get; } = new() {
        Sources = [new ParticleSource.Emitted(new SimulationShape.Solid { Extent = new Vector3(1f) }, ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(300) }, ParticleBirth.Dust)],
        Forces = [ParticleGravity.Earth, ParticleAir.Still, ParticleTurbulence.Breeze with { Strength = 0.05f }, ParticleMove.Plain],
    };

    [Description("What the particles fly through")]
    public Medium Medium { get; init; } = Medium.Air;

    public ParticleOverflow Overflow { get; init; }

    [Description("Keeps the system in the plane across its third axis, where births fan out and swirls turn within it")]
    public bool Flat { get; init; }

    [Description("Another run of the same design")]
    public uint Seed { get; init; }

    [MaxLength(16)] public Seq<ParticleSource> Sources { get; init; }

    [Description("From the first to the last")]
    [MaxLength(64)] public Seq<ParticleForce> Forces { get; init; }

    internal IO<BoundParticleDesign> Bound(MetalRenderer renderer) {
        Seq<FollowingRecord> sources = Sources.Map(static source => source.Stated).Strict();
        Seq<FollowingRecord> forces = Forces.Map(static force => force.Stated).Strict();
        return BoundFields.Of(renderer, Sources.Choose(static source => source.Field), (sources + forces).Map(static record => new FollowedRow(0, 0, record.Follows)))
            .Map(fields => new BoundParticleDesign(new simulation_particle_design {
                medium = Medium.Parameters(), overflow = (simulation_particle_overflow)Overflow, flat = Flat ? 1u : 0u, seed = Seed, passing = fields.Passing ? 1u : 0u,
            }, sources, forces, fields));
    }
}

internal sealed unsafe record BoundParticleDesign(simulation_particle_design Record, Seq<FollowingRecord> Sources, Seq<FollowingRecord> Forces, BoundFields Fields) {
    internal delegate scheduling_status DesignCall(simulation_particle_design* design);

    internal scheduling_status Stated(Option<FluidSimulation> fluid, DesignCall call)
        => SimulationSolver.Read(fluid, air => {
            using PinnedMemory pins = new();
            (field_node[] fields, field_node[] sources, field_node[] forces) = (Fields.Nodes(pins), Fields.Nodes(Sources, pins), Fields.Nodes(Forces, pins));
            simulation_particle_design stated = Record with {
                fields = pins.Of<field_node>(fields),
                field_count = (nuint)fields.Length,
                sources = pins.Of<field_node>(sources),
                source_count = (nuint)sources.Length,
                forces = pins.Of<field_node>(forces),
                force_count = (nuint)forces.Length,
                fluid = (simulation_fluid*)air,
            };
            scheduling_status status = call(&stated);
            GC.KeepAlive(this);
            return status;
        });
}

// --- [LOOKS]

public enum SpriteShape : ushort {
    [Description("Round, fading toward its rim over the softness")] Disc = (ushort)effect_sprite_shape.disc,
    [Description("Round and lit from one side, with a surface that bulges toward the eye")] Sphere = (ushort)effect_sprite_shape.sphere,
    [Description("The whole piece between its half axes, as paper or a grain of a picture")] Sheet = (ushort)effect_sprite_shape.sheet,
    [Description("Bell whose half axes reach three deviations")] Gaussian = (ushort)effect_sprite_shape.gaussian,
    [Description("One of the pictures given to the drawing")] Picture = (ushort)effect_sprite_shape.picture,
    [Description("One of the pictures given to the drawing, of distance to an outline in half axes and negative inside. Crisp at any size")] Outline = (ushort)effect_sprite_shape.outline,
}

[Description("Camera, light and moment particles are drawn for. Their light is in candela a square meter, as a black body gives it, and that of the lamps is taken as it stands")]
public sealed record ParticleView(Camera Camera) {
    [Description("One look for each source, the last for all that follow")]
    [MaxLength(16)] public Seq<ParticleLook> Looks { get; init; } = [ParticleLook.Dust];

    [Description("Camera as the shutter opened. Particles at rest then streak as it moves")] public Option<Camera> Opened { get; init; }
    [Description("Sun, a lamp so far away that its light comes from one direction")] public Option<EffectLamp.Distant> Sun { get; init; }
    public DomeLight Sky { get; init; } = new();
    [Description("Time the picture is exposed, which draws a moving particle as a streak")] public NodaTime.Duration Shutter { get; init; }
    [Description("Time by which the frame lies past the moment drawn, for a picture between two frames")] public NodaTime.Duration Ahead { get; init; }
    [Description("Smoke, fog and fire around the particles")] public Option<SurroundingVolumes> Volumes { get; init; }
    [Description("Primaries the picture is drawn in")] public Gamut Working { get; init; } = Gamut.StandardRgb;

    internal IO<(Seq<FollowingRecord> Looks, BoundFields Fields)> Bound(MetalRenderer renderer) {
        Seq<FollowingRecord> looks = Looks.Map(look => FollowingRecord.Of(0u, look.Stated(Working))).Strict();
        return BoundFields.Of(renderer, [], looks.Map(static look => new FollowedRow(0, 0, look.Follows))).Map(fields => (looks, fields));
    }

    internal simulation_particle_sight Sight(SimulationDomain domain, NodaTime.Duration interval)
        => new() {
            domain = domain.Record, view = Camera.Metric(), opened = Opened.IfNone(Camera).Metric(), up = Vector3.UnitZ, froxels = Slices.Map(static slices => slices.Froxels).IfNone(default(effect_froxels)),
            sun = Sun.Map(static lamp => new metal_distant_light {
                direction = Vector3.Normalize(lamp.Direction), irradiance = lamp.Radiance * (float)(double.Pi * double.Pow(double.Sin((double)lamp.Radius.Radians), 2d)),
            }).IfNone(default(metal_distant_light)),
            dome = new metal_dome_light { above = Sky.Above, below = Sky.Below }, shutter = (float)Shutter.TotalSeconds, ahead = (float)Ahead.TotalSeconds, interval = (float)interval.TotalSeconds,
        };

    internal Option<VolumeSlices> Slices => Volumes.Bind(static held => held.Slices);
}

// --- [SYSTEM]

[Description("Living particles of one frame, for a kernel of the caller's own to read. Hold the frame until that work has ended")]
public sealed record SolvedParticles(
    [property: Description("A simulation_particle at each place the order lists")] KernelRows Particles,
    [property: Description("A simulation_particle_home at each of those places, with its color and where it was born")] KernelRows Homes,
    [property: Description("Places of the living, those born first before those born later")] KernelRows Order,
    [property: Description("How many are living, a uint")] KernelRows Count, SimulationFrame Frame);

public sealed unsafe class ParticleSimulation : SimulationSolver {
    private readonly ParticleSpace _space;
    private readonly NodaTime.Duration _interval;

    [Description("Most particles alive at once")]
    public uint Capacity { get; }

    private ParticleSimulation(MetalRenderer renderer, SimulationLibrary library, nint particles, ParticleSpace space, uint capacity, NodaTime.Duration interval)
        : base(renderer, library, particles, static address => NativeMethods.simulation_particles_destroy((simulation_particles*)address)) => (_space, Capacity, _interval) = (space, capacity, interval);

    internal static IO<ParticleSimulation> Of(SimulationWorld world, SimulationLibrary library, ParticleSpace space, uint capacity, ParticleDesign design)
        => design.Bound(world.Renderer).Bind(bound => world.Made<simulation_particles, ParticleSimulation>(nameof(ParticleSimulation), (native, particles, error) => bound.Stated(space.Fluid, stated => {
            simulation_domain box = space.Domain.Record;
            return NativeMethods.simulation_particles_create(native, &box, capacity, stated, particles, error);
        }), (renderer, particles) => new ParticleSimulation(renderer, library, particles, space, capacity, world.Clock.Frame)));

    [Description("Holds from the next frame the world solves, and the living go on under it")]
    public IO<Unit> Edit(ParticleDesign design)
        => design.Bound(Renderer).Bind(bound => IO.lift(() => Read(particles => SimulationLibrary.Called(error =>
            bound.Stated(_space.Fluid, stated => NativeMethods.simulation_particles_edit((simulation_particles*)particles, stated, error)), nameof(ParticleSimulation)))));

    public IO<SolvedParticles> Solved(SimulationFrame frame)
        => Stored(frame).Map(held => new SolvedParticles(
            Rows<simulation_particle>(held.Particles, (int)Capacity), Rows<simulation_particle_home>(held.Homes, (int)Capacity), Rows<uint>(held.Order, (int)Capacity), Rows<uint>(held.Store, 1), frame));

    [Description("The particles of a frame as a camera sees them, to lay over a picture, hide behind its depth and draw. Hold the frame until the GPU has drawn it")]
    public IO<SpriteScene> Seen(SimulationFrame frame, ParticleView view)
        => from stored in Stored(frame)
           from bound in view.Bound(Renderer)
           let run = new KernelRun(Shown(view, bound.Looks, bound.Fields, stored), KernelOutput.Rows.Of<effect_sprite>((int)Capacity))
           select new SpriteScene(view.Camera, run.Rows()) { Count = Rows<uint>(stored.Store, 1), Volumes = view.Volumes, Sun = view.Sun.Map(static lamp => lamp.Direction) };

    // --- [STATE]

    private IO<(IMTLBuffer Particles, IMTLBuffer Homes, IMTLBuffer Order, IMTLBuffer Store, double Time)> Stored(SimulationFrame frame)
        => IO.lift(() => frame.Read(instant => Read(particles => {
            simulation_particle_buffers found = default;
            simulation_particle_buffers* buffers = &found;
            return SimulationLibrary.Called(error => NativeMethods.simulation_particles_buffers_read((simulation_particles*)particles, (simulation_frame*)instant, buffers, error), nameof(ParticleSimulation))
                .Bind(_ => (Held(buffers->particles), Held(buffers->homes), Held(buffers->order), Held(buffers->store)).Apply((all, homes, order, store) => (all, homes, order, store, buffers->time)).As());
        })));

    private static Fin<IMTLBuffer> Held(void* buffer) => Optional(Runtime.GetINativeObject<IMTLBuffer>((nint)buffer, owns: false)).ToFin(Fault.Of(MetalReason.Missing, nameof(simulation_particle_buffers)));

    private static KernelRows.Held Rows<T>(IMTLBuffer buffer, int count) where T : unmanaged => new(BufferLease.Lent(buffer), count, sizeof(T));

    // --- [SPRITES]

    private KernelPlan Shown(ParticleView view, Seq<FollowingRecord> looks, BoundFields fields, (IMTLBuffer Particles, IMTLBuffer Homes, IMTLBuffer Order, IMTLBuffer Store, double Time) stored) {
        return new KernelPlan(typeof(ParticleSimulation).Assembly, BundledNativeLibrary.Export(nameof(NativeMethods.simulation_particle_sprites_plan)), view.Camera.Lens.Extent, Stated) {
            Reads = [
                ((uint)simulation_particle_sprites_role.particles, Rows<simulation_particle>(stored.Particles, (int)Capacity)), ((uint)simulation_particle_sprites_role.homes, Rows<simulation_particle_home>(stored.Homes, (int)Capacity)),
                ((uint)simulation_particle_sprites_role.order, Rows<uint>(stored.Order, (int)Capacity)),
                ((uint)simulation_particle_sprites_role.store, Rows<simulation_particle_store>(stored.Store, 1)),
                .. view.Slices.Bind(static slices => slices.Fluence).Map(static fluence => ((uint)simulation_particle_sprites_role.fluence, (KernelResource)fluence)).ToSeq(),
                .. Pictures().Map(static (texture, number) => ((uint)simulation_particle_sprites_role.pictures + (uint)number, (KernelResource)new KernelVolume.Held(TextureLease.Lent(texture)))),
            ],
            Writes = [(uint)simulation_particle_sprites_role.sprites],
        };

        (nint Address, IDisposable Owner) Stated() {
            PinnedMemory pins = new();
            (field_node[] nodes, field_node[] rows) = (fields.Nodes(pins), fields.Nodes(looks, pins));
            return ((nint)pins.Of<simulation_particle_drawing>(new[] {
                new simulation_particle_drawing {
                    fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length, looks = pins.Of<field_node>(rows), look_count = (nuint)rows.Length, capacity = Capacity,
                    sight = view.Sight(_space.Domain, _interval), time = stored.Time,
                },
            }), pins);
        }

        Seq<IMTLTexture> Pictures() {
            (nint address, IDisposable owner) = Stated();
            using (owner) {
                field_picture_slot[] slots = new field_picture_slot[NativeMethods.simulation_particles_picture_limit];
                fixed (field_picture_slot* first = slots) {
                    int count = (int)NativeMethods.simulation_particle_sprites_pictures_read((simulation_particle_drawing*)address, first, (nuint)slots.Length);
                    return toSeq(slots.Take(count)).Choose(slot => fields.Textures.Find(texture => (nint)texture.Handle == (nint)slot.texture)).Strict();
                }
            }
        }
    }
}
