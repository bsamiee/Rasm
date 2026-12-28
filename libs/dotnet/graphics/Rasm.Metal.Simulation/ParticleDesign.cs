using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FORCES]

[Description("What moves or changes a particle. Pushes add up until a move applies them")]
public readonly union ParticleForce(
    ParticleGravity, ParticleAir, ParticleWater, ParticleTurbulence, ParticleAttraction, ParticleFlock, ParticleLimit, ParticleBurning, ParticleHeat, ParticleMove, ParticleCollision, ParticleEnd) {
    internal FollowingRecord Stated
        => this switch {
            ParticleGravity held => FollowingRecord.Of((uint)simulation_particle_force.gravity, held.Stated()),
            ParticleWater held => FollowingRecord.Of((uint)simulation_particle_force.water, held.Stated()),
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
        public Followed<NodaTime.Duration> Moment { get; init; }
    }

    [Description("Particles of other sources, named by their place in the design from 0. Children can have children")]
    public sealed record Children(Seq<int> Parents, ParticleBirth Birth) : ParticleSource(Birth) {
        [Description("Star of glowing drops at the end of each spark of mild steel, which are the particles of the first source")]
        public static Children SteelBurst { get; } = Of(ParticleChildSourcePresets.SteelBurst.Value, ParticleChildSourcePresets.SteelBurstBirth);

        [Description("Children by name, with their titles and where their numbers come from")]
        public static Seq<Preset<Children>> Presets { get; } = [ParticleChildSourcePresets.SteelBurst.Map(static _ => SteelBurst)];

        [Description("Time from one birth to the next while the parent lives. None gives birth as the parent ends, by its age or by a force, and never as it leaves the box")]
        public Option<NodaTime.Duration> Every { get; init; }

        [Description("Children at each birth")]
        [Range(0, 65535)] public uint Count { get; init; } = 20u;

        [Description("Share of the velocity of the parent they start with")]
        [Range(-1d, 1d)] public float Inherited { get; init; } = 0.5f;

        private static Children Of(simulation_particle_child_source stated, ParticleBirth birth)
            => new(toSeq(Range(0, ParticleTypes.simulation_particle_source_limit)).Filter(place => (stated.parents >> place & 1u) is not 0u).Strict(), birth) {
                Every = stated.occasion is simulation_particle_occasion.flight ? Some(NodaTime.Duration.FromSeconds(stated.every)) : None, Count = stated.count, Inherited = stated.inherited, Seed = stated.seed,
            };
    }

    [Description("Another set of births")]
    public uint Seed { get; init; }

    internal Option<SimulationShape> Region => this switch { Emitted source => source.Shape, Grid source => source.Shape, Children => None };

    internal FollowingRecord Stated {
        get {
            (simulation_particle_birth birth, Seq<FieldPart.Following> follows) = Birth.Stated();
            return this switch {
                Emitted source => FollowingRecord.Of((uint)simulation_particle_origin.shape, StatedNumber.Within(Field.Offset(static (ref simulation_particle_shape_source row) => ref row.birth), follows),
                    fields => new simulation_particle_shape_source { shape = source.Shape.Record(fields), emission = source.Emission.Parameters(), birth = birth, even = source.Even ? 1u : 0u, seed = Seed }),
                Grid source => Crumbling(source, source.Moment.Stated(Field.Offset(static (ref simulation_particle_grid_source row) => ref row.moment), 1u, static held => new((float)held.TotalSeconds))),
                Children source => FollowingRecord.Of((uint)simulation_particle_origin.child, StatedNumber.Within(Field.Offset(static (ref simulation_particle_child_source row) => ref row.birth), follows), _ => new simulation_particle_child_source {
                    parents = source.Parents.Filter(static parent => parent is >= 0 and < ParticleTypes.simulation_particle_source_limit).Fold(0u, static (held, parent) => held | (1u << parent)),
                    occasion = source.Every.IsSome ? simulation_particle_occasion.flight : simulation_particle_occasion.death, count = source.Count,
                    every = source.Every.Map(static held => (float)held.TotalSeconds).IfNone(0f), inherited = source.Inherited, seed = Seed, birth = birth,
                }),
            };

            FollowingRecord Crumbling(Grid source, StatedNumber moment)
                => FollowingRecord.Of((uint)simulation_particle_origin.grid, StatedNumber.Within(Field.Offset(static (ref simulation_particle_grid_source row) => ref row.birth), follows) + moment.Follows,
                    fields => new simulation_particle_grid_source { shape = source.Shape.Record(fields), width = (float)source.Width.Meters, moment = moment.Value.X, birth = birth, seed = Seed });
        }
    }
}

// --- [DESIGN]

[Description("What gives birth to particles and what moves, burns and ends them")]
public sealed record ParticleDesign {
    [Description("Glowing iron from a grinder that burns in the air, falls and bounces")]
    public static ParticleDesign Sparks { get; } = new() {
        Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, UnitsNet.Length.FromMillimeters(4)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(1500) }, ParticleBirth.Spark)],
        Forces = [ParticleGravity.Earth, ParticleAir.Still, ParticleBurning.Iron, ParticleHeat.Iron, ParticleMove.Plain, ParticleCollision.Ground],
    };

    [Description("Glowing mild steel from a grinder, whose sparks end in stars")]
    public static ParticleDesign SteelSparks { get; } = Sparks with {
        Sources = [.. Sparks.Sources.Map(static source => source with { Birth = ParticleBirth.SteelSpark }), ParticleSource.Children.SteelBurst],
    };

    [Description("Char that rises from a fire on its warm air and burns out")]
    public static ParticleDesign Embers { get; } = new() {
        Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, UnitsNet.Length.FromCentimeters(15)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(60) }, ParticleBirth.Ember)],
        Forces = [
            ParticleGravity.Earth, ParticleAir.Still with { WindZ = UnitsNet.Speed.FromMetersPerSecond(1.6) }, ParticleTurbulence.Breeze, ParticleBurning.Char, ParticleHeat.Char, ParticleMove.Plain,
            new ParticleEnd { When = new Followed<float>(1f) { Field = Reading(ParticleQuantity.Temperature), Points = [(500f, 1f), (650f, 0f)] } },
        ],
    };

    [Description("Fine dust that hangs in the air of a room")]
    public static ParticleDesign Dust { get; } = new() {
        Sources = [new ParticleSource.Emitted(new SimulationShape(Vector3.Zero, new Vector3(1f)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(300) }, ParticleBirth.Dust)],
        Forces = [ParticleGravity.Earth, ParticleAir.Still, ParticleTurbulence.Breeze with { Strength = 0.05f }, ParticleMove.Plain],
    };

    [Description("What the particles fly through")]
    public AmbientFluid Medium { get; init; } = AmbientFluid.Air;

    public ParticleOverflow Overflow { get; init; }

    [Description("Keeps the system in the plane across its third axis, where births fan out and swirls turn within it")]
    public bool Flat { get; init; }

    [Description("Another run of the same design")]
    public uint Seed { get; init; }

    [MaxLength(ParticleTypes.simulation_particle_source_limit)] public Seq<ParticleSource> Sources { get; init; }

    [Description("From the first to the last")]
    [MaxLength(ParticleTypes.simulation_particle_row_limit)] public Seq<ParticleForce> Forces { get; init; }

    [Description("A quantity of the particle that follows it, for its own numbers and those of its look alone. The seed gives another draw of the same particle")]
    public static Field Reading(ParticleQuantity quantity, uint seed = 0u) => Field.Of(new simulation_particle_reading { quantity = quantity, seed = seed });

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer) {
        Seq<FollowingRecord> sources = Sources.Map(static source => source.Stated).Strict();
        Seq<FollowingRecord> forces = Forces.Map(static force => force.Stated).Strict();
        return BoundFields.Of(renderer, Sources.Choose(static source => source.Region), sources + forces).Map(fields => new BoundScene((air, pins) => {
            (field_node[] followed, field_node[] births, field_node[] pushes) = (fields.Nodes(pins), fields.Nodes(sources, pins), fields.Nodes(forces, pins));
            return (nint)pins.Of<simulation_particle_design>(new[] {
                new simulation_particle_design {
                    medium = Medium.Carrier, overflow = Overflow, flat = Flat ? 1u : 0u, seed = Seed, passing = BoundFields.Passing(fields.Shown),
                    fields = pins.Of<field_node>(followed), field_count = (nuint)followed.Length, sources = pins.Of<field_node>(births), source_count = (nuint)births.Length,
                    forces = pins.Of<field_node>(pushes), force_count = (nuint)pushes.Length, fluid = (simulation_fluid*)air,
                },
            });
        }));
    }
}

// --- [VIEW]

[Description("Camera, light and moment particles are drawn for. Their light is in candela a square meter, as a black body gives it, and that of the lamps is taken as it stands")]
public sealed record ParticleView(Camera Camera) {
    [Description("One look for each source, the last for all that follow")]
    [MaxLength(ParticleTypes.simulation_particle_source_limit)] public Seq<ParticleLook> Looks { get; init; } = [ParticleLook.Dust];

    [Description("Camera as the shutter opened. Particles at rest then streak as it moves")] public Option<Camera> Opened { get; init; }
    [Description("Sun, a lamp so far away that its light comes from one direction")] public Option<EffectLamp.Distant> Sun { get; init; }
    public DomeLight Sky { get; init; } = new();
    [Description("Time the picture is exposed, which draws a moving particle as a streak")] public NodaTime.Duration Shutter { get; init; }
    [Description("Time by which the frame lies past the moment drawn, for a picture between two frames")] public NodaTime.Duration Ahead { get; init; }
    [Description("Smoke, fog and fire around the particles")] public Option<SurroundingVolumes> Volumes { get; init; }
    [Description("Primaries the picture is drawn in")] public Gamut Working { get; init; } = Gamut.StandardRgb;

    private Option<VolumeSlices> Slices => Volumes.Bind(static held => held.Slices);

    internal IO<SpriteScene> Seen(Solver<ParticleDesign> particles, LivingParticles living, NodaTime.Duration interval) => Bound(particles.Renderer, Looks, Working).Map(bound => Seen(bound, particles, living, interval));

    [Description("Looks with the pictures they follow, for as many cameras and moments as are drawn with them")]
    internal static IO<(BoundFields Fields, Seq<FollowingRecord> Looks)> Bound(MetalRenderer renderer, Seq<ParticleLook> looks, Gamut working) {
        Seq<FollowingRecord> stated = looks.Map(look => FollowingRecord.Of(0u, look.Stated(working))).Strict();
        return BoundFields.Of(renderer, [], stated).Map(fields => (fields, stated));
    }

    internal SpriteScene Seen((BoundFields Fields, Seq<FollowingRecord> Looks) bound, Solver<ParticleDesign> particles, LivingParticles living, NodaTime.Duration interval)
        => new(Camera, new KernelRun(Shown(bound.Fields, bound.Looks, living, particles, interval), KernelOutput.Rows.Of<effect_sprite>((int)particles.Capacity)).Rows()) {
            Count = Some(living.Count), Volumes = Volumes, Sun = Sun.Map(static lamp => lamp.Direction),
        };

    private unsafe KernelPlan Shown(BoundFields fields, Seq<FollowingRecord> looks, LivingParticles living, Solver<ParticleDesign> particles, NodaTime.Duration interval) {
        return new KernelPlan(typeof(ParticleView).Assembly, BundledNativeLibrary.Export(nameof(NativeMethods.simulation_particle_sprites_plan)), Camera.Lens.Extent, Stated) {
            Reads = [
                ((uint)simulation_particle_sprites_role.particles, living.Particles), ((uint)simulation_particle_sprites_role.homes, living.Homes),
                ((uint)simulation_particle_sprites_role.order, living.Order), ((uint)simulation_particle_sprites_role.store, living.Store),
                .. Slices.Bind(static slices => slices.Fluence).Map(static fluence => ((uint)simulation_particle_sprites_role.fluence, (KernelResource)fluence)).ToSeq(),
                .. Pictures().Map(static (texture, number) => ((uint)simulation_particle_sprites_role.pictures + (uint)number, (KernelResource)new KernelVolume.Held(TextureLease.Lent(texture)))),
            ],
            Writes = [(uint)simulation_particle_sprites_role.sprites],
        };

        (nint Address, IDisposable Owner) Stated() {
            PinnedMemory pins = new();
            try {
                return (Drawing(pins), pins);
            } catch {
                pins.Dispose();
                throw;
            }
        }

        nint Drawing(PinnedMemory pins) {
            (field_node[] nodes, field_node[] rows) = (fields.Nodes(pins), fields.Nodes(looks, pins));
            return (nint)pins.Of<simulation_particle_drawing>(new[] {
                new simulation_particle_drawing {
                    fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length, looks = pins.Of<field_node>(rows), look_count = (nuint)rows.Length, capacity = particles.Capacity, time = living.Time,
                    sight = new simulation_particle_sight {
                        domain = particles.Domain.Record, view = Camera.Metric(), opened = Opened.IfNone(Camera).Metric(), up = Vector3.UnitZ, froxels = Slices.Map(static slices => slices.Froxels).IfNone(default(effect_froxels)),
                        sun = Sun.Map(static lamp => new shading_distant_light {
                            direction = Vector3.Normalize(lamp.Direction), irradiance = lamp.Radiance * (float)(double.Pi * double.Pow(double.Sin((double)lamp.Radius.Radians), 2d)),
                        }).IfNone(default(shading_distant_light)),
                        dome = new shading_dome_light { above = Sky.Above, below = Sky.Below }, shutter = (float)Shutter.TotalSeconds, ahead = (float)Ahead.TotalSeconds, interval = (float)interval.TotalSeconds,
                    },
                },
            });
        }

        Seq<IMTLTexture> Pictures() {
            (nint address, IDisposable owner) = Stated();
            using (owner) {
                field_picture_slot[] slots = new field_picture_slot[NativeMethods.simulation_particles_picture_limit];
                fixed (field_picture_slot* first = slots) {
                    int count = (int)NativeMethods.simulation_particle_sprites_pictures_read((simulation_particle_drawing*)address, first, (nuint)slots.Length);
                    return toSeq(slots.Take(count)).Choose(slot => fields.Bound.Find(held => (nint)held.Texture.Handle == (nint)slot.texture).Map(static held => held.Texture)).Strict();
                }
            }
        }
    }
}
