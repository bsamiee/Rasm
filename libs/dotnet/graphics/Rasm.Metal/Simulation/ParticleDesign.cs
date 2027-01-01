using System.ComponentModel.DataAnnotations;
using System.Numerics;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ParticleForce(
    ParticleGravity, ParticleAir, ParticleWater, ParticleTurbulence, ParticleAttraction, ParticleFlock, ParticleLimit, ParticleBurning, ParticleHeat, ParticleMove, ParticleCollision, ParticleEnd) {
    internal FollowingRecord Stated
        => this switch {
            ParticleGravity held => FollowingRecord.Of(simulation_particle_force.gravity, held.Stated()),
            ParticleWater held => FollowingRecord.Of(simulation_particle_force.water, held.Stated()),
            ParticleAir held => FollowingRecord.Of(simulation_particle_force.air, held.Stated()),
            ParticleTurbulence held => FollowingRecord.Of(simulation_particle_force.turbulence, held.Stated()),
            ParticleAttraction held => FollowingRecord.Of(simulation_particle_force.attraction, held.Stated()),
            ParticleFlock held => FollowingRecord.Of(simulation_particle_force.flock, held.Stated()),
            ParticleLimit held => FollowingRecord.Of(simulation_particle_force.limit, held.Stated()),
            ParticleBurning held => FollowingRecord.Of(simulation_particle_force.burning, held.Stated()),
            ParticleHeat held => FollowingRecord.Of(simulation_particle_force.heat, held.Stated()),
            ParticleMove held => FollowingRecord.Of(simulation_particle_force.move, held.Stated()),
            ParticleCollision held => FollowingRecord.Of(simulation_particle_force.collision, held.Stated()),
            ParticleEnd held => FollowingRecord.Of(simulation_particle_force.end, held.Stated()),
        };
}

public closed record ParticleSource(ParticleBirth Birth) {
    public sealed record Emitted(SimulationShape Shape, ParticleEmission Emission, ParticleBirth Birth) : ParticleSource(Birth) {
        public bool Even { get; init; } = true;
    }

    public sealed record Grid(SimulationShape Shape, UnitsNet.Length Width, ParticleBirth Birth) : ParticleSource(Birth) {
        public Followed<NodaTime.Duration> Moment { get; init; }
    }

    public sealed record Children(Seq<int> Parents, ParticleBirth Birth) : ParticleSource(Birth) {
        public static Children SteelBurst { get; } = Of(ParticleChildSourcePresets.SteelBurst.Value, ParticleChildSourcePresets.SteelBurstBirth);
        public static Seq<Preset<Children>> Presets { get; } = [ParticleChildSourcePresets.SteelBurst.Map(static _ => SteelBurst)];

        public Option<NodaTime.Duration> Every { get; init; }

        [Range(0, 65535)] public uint Count { get; init; } = 20u;

        [Range(-1d, 1d)] public float Inherited { get; init; } = 0.5f;

        private static Children Of(simulation_particle_child_source stated, ParticleBirth birth)
            => new(toSeq(Range(0, ParticleTypes.simulation_particle_source_limit)).Filter(place => (stated.parents >> place & 1u) is not 0u).Strict(), birth) {
                Every = stated.occasion is simulation_particle_occasion.flight ? Some(NodaTime.Duration.FromSeconds(stated.every)) : None, Count = stated.count, Inherited = stated.inherited, Seed = stated.seed,
            };
    }

    public uint Seed { get; init; }

    internal Option<SimulationShape> Region => this switch { Emitted source => source.Shape, Grid source => source.Shape, Children => None };

    internal FollowingRecord Stated {
        get {
            (simulation_particle_birth birth, Seq<FieldPart.Following> follows) = Birth.Stated();
            return this switch {
                Emitted source => FollowingRecord.Of(simulation_particle_origin.shape, StatedNumber.Within(Field.Offset(static (ref simulation_particle_shape_source row) => ref row.birth), follows),
                    fields => new simulation_particle_shape_source { shape = source.Shape.Record(fields), emission = source.Emission.Parameters(), birth = birth, even = source.Even.Flag, seed = Seed }),
                Grid source => Crumbling(source, source.Moment.Stated(Field.Offset(static (ref simulation_particle_grid_source row) => ref row.moment), 1u, static held => new((float)held.TotalSeconds))),
                Children source => FollowingRecord.Of(simulation_particle_origin.child, StatedNumber.Within(Field.Offset(static (ref simulation_particle_child_source row) => ref row.birth), follows), _ => new simulation_particle_child_source {
                    parents = source.Parents.Filter(static parent => parent is >= 0 and < ParticleTypes.simulation_particle_source_limit).Fold(0u, static (held, parent) => held | (1u << parent)),
                    occasion = source.Every.IsSome ? simulation_particle_occasion.flight : simulation_particle_occasion.death, count = source.Count,
                    every = source.Every.Map(static held => (float)held.TotalSeconds).IfNone(0f), inherited = source.Inherited, seed = Seed, birth = birth,
                }),
            };

            FollowingRecord Crumbling(Grid source, StatedNumber moment)
                => FollowingRecord.Of(simulation_particle_origin.grid, StatedNumber.Within(Field.Offset(static (ref simulation_particle_grid_source row) => ref row.birth), follows) + moment.Follows,
                    fields => new simulation_particle_grid_source { shape = source.Shape.Record(fields), width = (float)source.Width.Meters, moment = moment.Value.X, birth = birth, seed = Seed });
        }
    }
}

public sealed record ParticleDesign {
    public static ParticleDesign Sparks { get; } = new() {
        Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, UnitsNet.Length.FromMillimeters(4)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(1500) }, ParticleBirth.Spark)],
        Forces = [ParticleGravity.Earth, ParticleAir.Still, ParticleBurning.Iron, ParticleHeat.Iron, ParticleMove.Plain, ParticleCollision.Ground],
    };

    public static ParticleDesign SteelSparks { get; } = Sparks with {
        Sources = [.. Sparks.Sources.Map(static source => source with { Birth = ParticleBirth.SteelSpark }), ParticleSource.Children.SteelBurst],
    };

    public static ParticleDesign Embers { get; } = new() {
        Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, UnitsNet.Length.FromCentimeters(15)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(60) }, ParticleBirth.Ember)],
        Forces = [
            ParticleGravity.Earth, ParticleAir.Still with { WindZ = UnitsNet.Speed.FromMetersPerSecond(1.6) }, ParticleTurbulence.Breeze, ParticleBurning.Char, ParticleHeat.Char, ParticleMove.Plain,
            new ParticleEnd { When = new Followed<float>(1f) { Field = Reading(ParticleQuantity.Temperature), Points = [(500f, 1f), (650f, 0f)] } },
        ],
    };

    public static ParticleDesign Dust { get; } = new() {
        Sources = [new ParticleSource.Emitted(new SimulationShape(Vector3.Zero, new Vector3(1f)), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(300) }, ParticleBirth.Dust)],
        Forces = [ParticleGravity.Earth, ParticleAir.Still, ParticleTurbulence.Breeze with { Strength = 0.05f }, ParticleMove.Plain],
    };

    public AmbientFluid Medium { get; init; } = AmbientFluid.Air;
    public ParticleOverflow Overflow { get; init; }
    public bool Flat { get; init; }
    public uint Seed { get; init; }
    public Seq<ParticleSource> Sources { get; init; }
    public Seq<ParticleForce> Forces { get; init; }

    public static Field Reading(ParticleQuantity quantity, uint seed = 0u) => Field.Of(new simulation_particle_reading { quantity = quantity, seed = seed });

    internal unsafe IO<BoundScene<simulation_particle_design>> Bound(MetalRenderer renderer) {
        Seq<FollowingRecord> sources = Sources.Map(static source => source.Stated).Strict();
        Seq<FollowingRecord> forces = Forces.Map(static force => force.Stated).Strict();
        Seq<FollowedRow> rows = (sources + forces).Map(static record => new FollowedRow(0, 0, record.Follows));
        return BoundFields.Of(renderer, Sources.Choose(static source => source.Region), rows).Map(fields => new BoundScene<simulation_particle_design>((air, pins) => {
            (field_node[] followed, field_node[] births, field_node[] pushes) = (fields.Nodes(pins), fields.Nodes(sources, pins), fields.Nodes(forces, pins));
            return new simulation_particle_design {
                medium = Medium.Carrier, overflow = Overflow, flat = Flat.Flag, seed = Seed, passing = fields.Passing,
                fields = pins.Of<field_node>(followed), field_count = (nuint)followed.Length, sources = pins.Of<field_node>(births), source_count = (nuint)births.Length,
                forces = pins.Of<field_node>(pushes), force_count = (nuint)pushes.Length, fluid = (simulation_fluid*)air,
            };
        }));
    }
}

public sealed record ParticleView(Camera Camera) {
    public Seq<ParticleLook> Looks { get; init; } = [ParticleLook.Dust];
    public Option<Camera> Opened { get; init; }
    public Option<EffectLamp.Distant> Sun { get; init; }
    public DomeLight Sky { get; init; } = new();
    public NodaTime.Duration Shutter { get; init; }
    public NodaTime.Duration Ahead { get; init; }
    public Option<SurroundingVolumes> Volumes { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    private Option<VolumeSlices> Slices => Volumes.Bind(static held => held.Slices);

    internal static unsafe IO<Func<ParticleView, LivingParticles, SpriteScene>> Bound(MetalRenderer renderer, Seq<ParticleLook> styles, Gamut working, SimulationDomain domain, NodaTime.Duration interval) {
        Seq<(simulation_particle_look Record, Seq<FieldPart.Following> Follows)> looks = styles.Map(look => look.Stated(working)).Strict();
        Seq<Field> fields = Field.Ordered(looks.Bind(static look => look.Follows.Map(static part => part.Field)));
        Func<Field, uint> number = fields.Numbered();
        Seq<KernelResource> sources = BoundFields.Pictures(fields).Distinct().Strict();
        HashMap<KernelResource, int> places = toHashMap(sources.Map(static (source, index) => (source, index + 1)));
        return from planner in IO.lift(static () => SimulationLibrary.Export(nameof(SimulationNative.simulation_particle_sprites_plan)))
               from bound in sources.MapM(source => source is Picture { Content: PixelContent.Values { Whole: true } } image
                   ? renderer.Rendered(image).Map(static KernelResource (frame) => Picture.Of(frame.As(new PixelContent.Values())))
                   : IO.pure(source))
               select new Func<ParticleView, LivingParticles, SpriteScene>((view, living) => Seen(view, living, bound, planner));

        SpriteScene Seen(ParticleView view, LivingParticles living, Seq<KernelResource> bound, nint planner) {
            Seq<(uint Role, KernelResource Resource)> pictures = bound.IsEmpty ? [] : Pictures();
            KernelPlan plan = new(typeof(ParticleView).Assembly, planner, view.Camera.Lens.Extent, () => PlannedOperation.Pinned(Drawing)) {
                ShaderResource = SimulationLibrary.ShaderResource,
                Reads = [
                    ((uint)simulation_particle_sprites_role.particles, living.Particles), ((uint)simulation_particle_sprites_role.homes, living.Homes),
                    ((uint)simulation_particle_sprites_role.order, living.Order), ((uint)simulation_particle_sprites_role.store, living.Store),
                    .. view.Slices.Bind(static slices => slices.Fluence).Map(static fluence => ((uint)simulation_particle_sprites_role.fluence, (KernelResource)fluence)).ToSeq(),
                    .. pictures,
                ],
                Mipmapped = pictures.Filter(static row => row.Resource is Picture).Map(static row => row.Role).Strict(),
                Writes = [(uint)simulation_particle_sprites_role.sprites],
            };
            return new SpriteScene(view.Camera, new KernelRun(plan, KernelOutput.Rows.Of<effect_sprite>(living.Particles.Count)).Rows()) {
                Count = Some(living.Count), Volumes = view.Volumes, Sun = view.Sun.Map(static lamp => lamp.Direction),
            };

            nint Drawing(PinnedMemory pins) {
                field_node[] nodes = pins.Nodes(fields, number, source => places[source]);
                field_node[] rows = [.. looks.Map(look => pins.Node(0u, (nint)pins.Of<simulation_particle_look>(look.Record), look.Follows, number))];
                return (nint)pins.Of<simulation_particle_drawing>(new simulation_particle_drawing {
                    fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length, looks = pins.Of<field_node>(rows), look_count = (nuint)rows.Length, capacity = (uint)living.Particles.Count, time = living.Time,
                    sight = new simulation_particle_sight {
                        domain = domain.Record, view = view.Camera.Metric(), opened = view.Opened.IfNone(view.Camera).Metric(), up = Vector3.UnitZ, froxels = view.Slices.Map(static slices => slices.Froxels).IfNone(default(effect_froxels)),
                        sun = view.Sun.Map(static lamp => new shading_distant_light { direction = Vector3.Normalize(lamp.Direction), irradiance = lamp.Irradiance }).IfNone(default(shading_distant_light)),
                        dome = new shading_dome_light { above = view.Sky.Above, below = view.Sky.Below }, shutter = (float)view.Shutter.TotalSeconds, ahead = (float)view.Ahead.TotalSeconds, interval = (float)interval.TotalSeconds,
                    },
                });
            }

            Seq<(uint Role, KernelResource Resource)> Pictures() {
                using PinnedMemory pins = new();
                using SpanOwner<field_picture_slot> slots = SpanOwner<field_picture_slot>.Allocate(SimulationNative.simulation_particles_picture_limit);
                fixed (field_picture_slot* first = slots.Span) {
                    nuint count = SimulationNative.simulation_particle_sprites_pictures_read((simulation_particle_drawing*)Drawing(pins), first, (nuint)slots.Length);
                    return LanguageExt.Seq.createRange(slots.Span[..(int)nuint.Min(count, (nuint)slots.Length)])
                        .Map((slot, index) => bound.At((int)(nint)slot.texture - 1).Map(source => (Role: (uint)simulation_particle_sprites_role.pictures + (uint)index, Resource: source))).Somes().Strict();
                }
            }
        }
    }
}
