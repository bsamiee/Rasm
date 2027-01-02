using System.Numerics;
using System.Runtime.Versioning;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Metal;
using Microsoft.VisualStudio.Threading;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos27.0")]
public sealed record ScenePicture(IMTLTexture Radiance) {
    public static Seq<PlaneRole> Drawn { get; } = [
        PlaneRole.Normal, PlaneRole.DiffuseAlbedo, PlaneRole.SpecularAlbedo, PlaneRole.Roughness, PlaneRole.Depth, PlaneRole.Motion, PlaneRole.SpecularHitDistance, PlaneRole.Reactive, PlaneRole.ObjectId,
    ];

    public FrozenDictionary<PlaneRole, FrameTexture> Planes { get; init; } = FrozenDictionary<PlaneRole, FrameTexture>.Empty;
    public Option<DepthRange> Depth { get; init; }
    public Option<IMTLTexture> Reflected { get; init; }
    public Option<IMTLTexture> Follows { get; init; }
    public bool Restarts { get; init; }

    internal Seq<NativeHandle> Outputs => Seq(Radiance.Handle, Reflected.Map(static held => held.Handle).IfNone(default(NativeHandle)))
        + Drawn.Map(role => Planes.TryGetValue(role, out FrameTexture held) ? held.Texture.Handle : default).Strict();

    internal unsafe Fin<material_picture> Parameters {
        get {
            return Fault.Unless(toSeq(Planes.Keys).ForAll(static role => Drawn.Exists(drawn => drawn == role)), MetalReason.Unsupported, nameof(Planes)).Map(_ => new material_picture {
                radiance = (void*)(nint)Radiance.Handle, reflected = Pointer(Reflected), follows = Pointer(Follows), normals = Plane(PlaneRole.Normal), diffuse = Plane(PlaneRole.DiffuseAlbedo),
                specular = Plane(PlaneRole.SpecularAlbedo), roughness = Plane(PlaneRole.Roughness), depths = Plane(PlaneRole.Depth), motions = Plane(PlaneRole.Motion),
                reflections = Plane(PlaneRole.SpecularHitDistance), changes = Plane(PlaneRole.Reactive), identities = Plane(PlaneRole.ObjectId),
            });

            void* Plane(PlaneRole role) => Planes.TryGetValue(role, out FrameTexture held) ? (void*)(nint)held.Texture.Handle : null;

            static void* Pointer(Option<IMTLTexture> texture) => (void*)texture.Map(static held => (nint)held.Handle).IfNone(0);
        }
    }

    public Fin<SurfaceLight> From(SceneFrame frame) {
        return from view in frame.Views is [var only] ? Fin.Succ(only) : Fault.Of(MetalReason.Unsupported, frame.Views.Count)
               from depths in Plane(PlaneRole.Depth).ToFin(Fault.Of(MetalReason.Missing, PlaneRole.Depth))
               select new SurfaceLight(Picture.Of(TextureLease.Lent(Radiance), new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb)), view.Camera, depths) {
                   Coding = view.Depth, Identities = Plane(PlaneRole.ObjectId),
               };

        Option<Picture> Plane(PlaneRole role) => Planes.TryGetValue(role, out FrameTexture held) ? Some(Picture.Of(TextureLease.Lent(held.Texture), new PixelContent.Values())) : None;
    }
}

[SupportedOSPlatform("macos27.0")]
public readonly union SceneTarget(PixelExtent, ScenePicture);

[SupportedOSPlatform("macos27.0")]
public sealed class SceneFrame : IDisposable {
    private readonly MetalRenderer _renderer;

    public TextureLease Picture { get; }
    public uint Samples { get; }
    public Seq<(Camera Camera, DepthRange Depth)> Views { get; }
    public (Vector3 Least, Vector3 Most) Bounds { get; }

    internal SceneFrame(MetalRenderer renderer, TextureLease picture, uint samples, Seq<(Camera Camera, DepthRange Depth)> views, (Vector3 Least, Vector3 Most) bounds)
        => (_renderer, Picture, Samples, Views, Bounds) = (renderer, picture, samples, views, bounds);

    public IO<PixelFrame> Pixels
        => Read(static held => new PixelFrame(default, held.Shape.Extent, new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb), held.Texels<Vector4>()));

    public IO<Unit> CopyTo(Memory<float> pixels) => Read(held => fun(() => held.Texels<float>().CopyTo(pixels.Span))());

    private IO<T> Read<T>(Func<TextureLease, T> read)
        => (from floating in IO.lift(Fault.Unless(Picture.Shape.Format is MTLPixelFormat.RGBA32Float, MetalReason.Unsupported, Picture.Shape.Format))
            from held in use(_renderer.Mapped(Picture))
            from value in IO.lift(() => read(held))
            select value).Bracket();

    public void Dispose() => Picture.Dispose();
}

[SupportedOSPlatform("macos27.0")]
public sealed class SceneRenderer : IDisposable {
    private const int LeastKept = 3;

    private sealed class Cache(int subjects, int lights) : IDisposable {
        internal IScopedCache<object, SceneStream> Streams { get; } = new ConcurrentLruBuilder<object, SceneStream>()
            .WithCapacity(int.Max(subjects, LeastKept)).AsScopedCache().WithAtomicGetOrAdd().Build();
        internal IScopedCache<SceneLighting, NativeLighting> Lightings { get; } = new ConcurrentLruBuilder<SceneLighting, NativeLighting>()
            .WithCapacity(int.Max(lights, LeastKept)).AsScopedCache().WithAtomicGetOrAdd().Build();

        public void Dispose() {
            Streams.Clear();
            Lightings.Clear();
        }
    }

    private readonly SingletonCache<(int Subjects, int Lights), Cache> _owners;
    private readonly Lifetime<Cache> _held;
    private readonly (int Subjects, int Lights) _capacity;
    private readonly Func<MaterialImage, IO<PixelFrame>> _opened;
    private bool _closed;

    public MetalMaterials Library { get; }

    public SceneRenderer(MetalMaterials library, int subjects = 8, Func<MaterialImage, IO<PixelFrame>>? opened = null, int lightings = 4)
        : this(library, new(), (subjects, lightings), opened ?? (static image => image.Open())) { }

    internal SceneRenderer(MetalMaterials library, SceneRenderer shared)
        : this(library, shared._owners, shared._capacity, shared._opened) { }

    private SceneRenderer(MetalMaterials library, SingletonCache<(int Subjects, int Lights), Cache> owners, (int Subjects, int Lights) capacity, Func<MaterialImage, IO<PixelFrame>> opened) {
        (Library, _owners, _capacity, _opened) = (library, owners, capacity, opened);
        _held = Acquire();
    }

    private Lifetime<Cache> Acquire() => _owners.Acquire(_capacity, static size => new Cache(size.Subjects, size.Lights));

    private bool Closed => Volatile.Read(ref _closed) || Library.IsClosed;

    public unsafe bool Supported => !Closed && Library.Native.Retained(static address => MetalMaterials.Interface->scene_supported((material_library*)address));

    // --- [DRAWING]

    public IO<SceneFrame> Draw(MaterialScene scene, SceneTarget target, SceneSampling? sampling = null, WorkPace? pace = null, Func<SceneFrame, IO<Unit>>? shown = null)
        => Apart(Lit(scene.Light, (renderer, lighting) => use(() => new SceneStream(Library, _opened))
            .Bind(stream => stream.Follow(new(renderer, scene, target, sampling ?? new(), pace ?? WorkPace.Shared) { Lighting = Some(lighting), Shown = shown }, stream.Ask())).Bracket()))
            .Bind(static frame => IO.lift(frame.ToFin(Errors.Cancelled)));

    public IO<Option<SceneFrame>> Follow(object subject, MaterialScene scene, SceneTarget target, Func<SceneFrame, IO<Unit>>? shown = null, SceneSampling? sampling = null, WorkPace? pace = null, int steps = int.MaxValue)
        => (from stream in use(IO.lift(() => Kept(static cache => cache.Streams, subject, _ => new SceneStream(Library, _opened))))
            from asked in IO.lift(stream.Value.Ask)
            from frame in Apart(Library.Renderer.Bind(renderer => stream.Value.Follow(new(renderer, scene, target, sampling ?? SceneSampling.Moving, pace ?? WorkPace.Shared) { Shown = shown, Steps = steps }, asked)))
            select frame).Bracket();

    public IO<(shading_light_environment Environment, shading_light Sun, IMTLTexture Radiance, IMTLTexture Filtered)> Surroundings(SceneLighting light)
        => Apart(Lit(light, static (_, lighting) => IO.lift(() => lighting.Environment)));

    private static IO<T> Apart<T>(IO<T> body) => IO.liftAsync(environment => Task.Run(() => body.RunAsync(environment).AsTask(), environment.Token));

    // --- [LIFETIMES]

    private IO<T> Lit<T>(SceneLighting light, Func<MetalRenderer, NativeLighting, IO<T>> body)
        => (from renderer in Library.Renderer
            from lighting in use(IO.lift(() => Kept(static cache => cache.Lightings, light, rig => NativeLighting.Of(Library, renderer, rig).RunSafe())))
            from value in body(renderer, lighting.Value)
            select value).Bracket();

    private Fin<Lifetime<T>> Kept<TKey, T>(Func<Cache, IScopedCache<TKey, T>> cache, TKey key, Func<TKey, Fin<T>> open) where TKey : notnull where T : IDisposable
        => Try.lift(() => {
            using Lifetime<Cache> held = Acquire();
            ObjectDisposedException.ThrowIf(Closed, this);
            return cache(held.Value).ScopedGetOrAdd(key, static (missing, make) => new Scoped<T>(make(missing).ThrowIfFail()), open);
        }).Run();

    // --- [CLEANUP]

    public void Dispose() {
        if (!Interlocked.Exchange(ref _closed, value: true))
            _held.Dispose();
    }
}

[SupportedOSPlatform("macos27.0")]
internal sealed record SceneRequest(MetalRenderer Renderer, MaterialScene Scene, SceneTarget Target, SceneSampling Sampling, WorkPace Pace) {
    internal Option<NativeLighting> Lighting { get; init; }
    internal Func<SceneFrame, IO<Unit>>? Shown { get; init; }
    internal int Steps { get; init; } = int.MaxValue;
}

[SupportedOSPlatform("macos27.0")]
internal sealed class SceneStream(MetalMaterials owner, Func<MaterialImage, IO<PixelFrame>> opened) : IDisposable {
    private sealed record Standing(NativeScene Native, MaterialScene Scene, HashMap<SceneShape.Contents, ulong> Contents, Seq<MaterialProgram> Used,
        HashMap<MaterialDesign, MaterialProgram> Programs, HashMap<MeshBody, PinnedMesh> Meshes, HashMap<SceneForm.Positions, TextureLease> Sheets) {
        internal HashMap<MaterialDesign, MaterialProgram> Current => Programs.Filter(static (design, program) => program.Shows(design));

        internal bool Shows(MaterialScene scene) => Scene.StandsAs(scene) && Programs.ForAll(static (design, program) => program.Shows(design));

        internal Unit Released(HashMap<MaterialDesign, MaterialProgram> programs = default, HashMap<MeshBody, PinnedMesh> meshes = default, HashMap<SceneForm.Positions, TextureLease> sheets = default) {
            ignore(Sheets.Filter((sheet, _) => !sheets.ContainsKey(sheet)).Values.Iter(static lease => lease.Dispose()));
            ignore(Programs.Filter((design, program) => !programs.Find(design).Exists(kept => ReferenceEquals(kept, program))).Values.Iter(static program => program.Dispose()));
            return Meshes.Filter((body, _) => !meshes.ContainsKey(body)).Values.Iter(static mesh => mesh.Dispose());
        }
    }

    private sealed record Aim(MetalRenderer Renderer, ScenePicture Picture, Option<TextureLease> Gathering, Seq<(Camera Camera, DepthRange Depth)> Views, (Vector3 Least, Vector3 Most) Bounds) {
        internal IO<SceneFrame> Frame(uint samples, bool shown)
            => Gathering.Match(Some: Renderer.Mapped, None: () => IO.lift(() => TextureLease.Lent(Picture.Radiance)).Bind(source => shown ? Copied(source) : IO.pure(source)))
                .Map(lease => new SceneFrame(Renderer, lease, samples, Views, Bounds));

        private IO<TextureLease> Copied(TextureLease source)
            => IO.lift(() => Renderer.Textures.Leased(source.Shape with { Usage = MTLTextureUsage.ShaderRead })).Transferring(
                copy => use(Renderer.Copy(source, copy)).Bind(static sent => sent.Completed).Bracket().Map(_ => copy), static copy => IO.lift(copy.Dispose));
    }

    private sealed record Progress(SceneFrame Frame, Option<(Func<SceneFrame, IO<Unit>> Shown, IO<Progress> Next)> Later);

    private readonly MetalMaterials _library = new(owner, shared: false);
    private readonly AsyncSemaphore _turn = new(1);
    private Option<Standing> _standing;
    private Option<NativeLighting> _lighting;
    private Option<TextureLease> _gathering;
    private ulong _revision;
    private Option<(MaterialScene Scene, SceneSampling Sampling, Option<DepthRange> Depth, Seq<NativeHandle> Outputs)> _drawn;
    private CancellationTokenSource _latest = new();

    internal CancellationToken Ask() {
        CancellationTokenSource asked = new();
        CancellationToken token = asked.Token;
        using CancellationTokenSource before = Interlocked.Exchange(ref _latest, asked);
        before.Cancel();
        return token;
    }

    internal IO<Option<SceneFrame>> Follow(SceneRequest request, CancellationToken asked) {
        return InTurn(
            from held in IO.lift(() => _standing.Filter(standing => standing.Shows(request.Scene)))
            from lighting in request.Lighting.Match(Some: IO.pure, None: () => Lit(request.Renderer, request.Scene.Light))
            from standing in held.Match(Some: IO.pure, None: () => Formed(request.Renderer, request.Scene))
            let previous = _gathering
            from progress in IO.lift(() => Aimed(standing.Native, request)).Transferring(
                aim => Gathered(standing, lighting, aim, request, asked),
                aim => IO.lift(() => aim.Gathering.Filter(lease => previous != Some(lease) && _gathering != Some(lease)).Iter(static lease => lease.Dispose())))
            select progress).Bind(first => first.Match(Some: progress => Monad.recur(progress, Delivered).As().Map(Some), None: static () => IO.pure(Option<SceneFrame>.None)));

        IO<Option<Progress>> InTurn(IO<Progress> draw)
            => use(IO.liftAsync(environment => _turn.EnterAsync(environment.Token))).Bind(_ => asked.IsCancellationRequested ? IO.pure(Option<Progress>.None) : draw.Map(Some)).Bracket();

        K<IO, Next<Progress, SceneFrame>> Delivered(Progress now)
            => now.Later.Match(
                Some: later => IO.pure(now.Frame).Transferring(frame => later.Shown(frame).Bind(_ => InTurn(later.Next)).Map(drawn => drawn.Match(
                    Some: next => fun(frame.Dispose)().Return(Next.Loop<Progress, SceneFrame>(next)), None: () => Next.Done<Progress, SceneFrame>(frame))), static frame => IO.lift(frame.Dispose)),
                None: () => IO.pure(Next.Done<Progress, SceneFrame>(now.Frame)));
    }

    private IO<NativeLighting> Lit(MetalRenderer renderer, SceneLighting light)
        => _lighting.Match(
            Some: held => held.Edited(light).Map(_ => held),
            None: () => NativeLighting.Of(_library, renderer, light).Map(made => {
                _lighting = Some(made);
                return made;
            }));

    // --- [SHAPES]

    private IO<Standing> Formed(MetalRenderer renderer, MaterialScene scene)
        => (from known in IO.lift(() => _standing.Map(static held => toSeq(held.Programs.Values).Map(static program => program.Pictures).Strict()).IfNone([]))
            from programs in Kept(_standing.Map(static held => held.Current), scene.Designs, design => MaterialProgram.Compiled(_library, design, opened, known))
            from meshes in Kept(_standing.Map(static held => held.Meshes), scene.Meshes, static body => IO.lift(body.Pin))
            from sheets in Kept(_standing.Map(static held => held.Sheets), scene.Sheets, sheet => NativeLighting.Leased(renderer, sheet.Meters, positions: true))
            from standing in IO.lift(environment => Stated(scene, programs, meshes, sheets, environment.Token))
            select standing).BracketFail();

    internal static IO<HashMap<TKey, T>> Kept<TKey, T>(Option<HashMap<TKey, T>> before, Seq<TKey> wanted, Func<TKey, IO<T>> open) where TKey : notnull where T : IDisposable
        => wanted.MapM(key => before.Bind(held => held.Find(key)).Match(Some: IO.pure, None: () => use(open(key))).Map(kept => (key, kept))).Map(static rows => toHashMap(rows));

    private Fin<Standing> Stated(MaterialScene scene, HashMap<MaterialDesign, MaterialProgram> programs, HashMap<MeshBody, PinnedMesh> meshes,
        HashMap<SceneForm.Positions, TextureLease> sheets, CancellationToken cancellation) {
        Seq<MaterialProgram> used = (toSeq(programs.Values) + scene.Formations.Choose(static formation => formation is MaterialProgram program ? Some(program) : None)).Distinct().Strict();
        Seq<SceneShape.Contents> held = scene.Shapes.Map(static shape => shape.Held).Strict();
        HashMap<SceneShape.Contents, ulong> before = _standing.Map(static standing => standing.Contents).IfNone(HashMap<SceneShape.Contents, ulong>());
        (Seq<SceneShape.Contents> kept, Seq<SceneShape.Contents> added) = held.Distinct().Strict().Partition(before.ContainsKey);
        ulong count = ulong.CreateChecked(added.Count);
        return Fault.Unless(count <= ulong.MaxValue - _revision, MetalReason.Oversize, nameof(SceneShape.Contents)).Bind(_ => {
            ulong last = _revision;
            _revision += count;
            HashMap<SceneShape.Contents, ulong> contents = toHashMap(kept.Choose(shape => before.Find(shape).Map(number => (shape, number)))
                + added.Map((shape, at) => (shape, number: last + (ulong)at + 1UL)));
            return NativeScene.Stated(_library, _standing.Map(static standing => standing.Native), used,
                pins => scene.Shapes.Zip(held).Traverse(row => contents.Find(row.Second).ToFin(Fault.Of(MetalReason.Missing, row.Second))
                    .Bind(number => row.First.Parameters(pins, programs, meshes, sheets, scene.Offset(row.First), number))).As(), cancellation)
                .MapFail(error => {
                    ignore(toSeq(sheets.Values).Filter(_ => error.HasReason(MaterialReason.Stalled)).Iter(static lease => ignore(lease.Detached())));
                    return error;
                })
                .Map(native => {
                    ignore(_standing.Iter(standing => standing.Released(programs, meshes, sheets)));
                    Standing next = new(native, scene, contents, used, programs, meshes, sheets);
                    (_standing, _drawn) = (Some(next), None);
                    return next;
                });
        });
    }

    // --- [PICTURES]

    private Fin<Aim> Aimed(NativeScene native, SceneRequest request) {
        Seq<SceneCamera> cameras = request.Scene.Cameras;
        (Vector3 Least, Vector3 Most) bounds = native.Bounds;
        return Fault.Unless(!cameras.IsEmpty, MetalReason.Missing, nameof(MaterialScene.Cameras)).Bind(_ => request.Target switch {
            PixelExtent extent =>
                from fits in Fault.Unless(extent.Width <= request.Renderer.Textures.LargestSide / cameras.Count, MetalReason.Oversize, (extent.Width, cameras.Count))
                from size in PixelExtent.Validated(extent.Width * cameras.Count, extent.Height)
                from views in Views(extent)
                from gathering in Gathering(request.Renderer, size)
                select new Aim(request.Renderer, new ScenePicture(gathering.Texture) { Follows = _gathering.Filter(held => held != gathering).Map(static held => held.Texture) },
                    Some(gathering), views, bounds),
            ScenePicture picture =>
                from split in Fault.Unless(picture.Radiance.Width % (nuint)cameras.Count is 0, MetalReason.Invalid, (picture.Radiance.Width, cameras.Count))
                from extent in PixelExtent.Validated((int)picture.Radiance.Width / cameras.Count, (int)picture.Radiance.Height)
                from views in Views(extent)
                select new Aim(request.Renderer, picture, None, views.Map(view => view with { Depth = picture.Depth.IfNone(view.Depth) }).Strict(), bounds),
        });

        Fin<Seq<(Camera Camera, DepthRange Depth)>> Views(PixelExtent extent)
            => cameras.Traverse(camera => camera switch {
                SceneFraming framing => native.Framed(framing, extent),
                Camera placed => placed.Focus.Traverse(static focus => focus.Focusing).As().Map(_ => (Camera: placed, Depth: DepthRange.Around(placed, bounds))),
            }).As().Map(static views => views.Strict());
    }

    private Fin<TextureLease> Gathering(MetalRenderer renderer, PixelExtent size)
        => _gathering.Filter(held => held.Shape.Extent == size).Match(Some: Fin.Succ,
            None: () => renderer.Textures.Leased(new TextureShape(size, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite)));

    private IO<Progress> Gathered(Standing standing, NativeLighting lighting, Aim aim, SceneRequest request, CancellationToken asked) {
        ScenePicture picture = aim.Picture;
        uint goal = request.Sampling.Target;
        (MaterialScene Scene, SceneSampling Sampling, Option<DepthRange> Depth, Seq<NativeHandle> Outputs) drawing =
            (request.Scene, request.Sampling.Gathering, picture.Depth, picture.Outputs);
        bool follows = !picture.Restarts && picture.Follows.ForAll(previous => previous.Handle == picture.Radiance.Handle) && _drawn == Some(drawing);
        uint start = follows ? standing.Native.Samples(picture.Radiance) : 0u;
        return IO.lift(picture.Parameters).Bind(planes => {
            material_shot[] shots = [.. aim.Views.Map(view => request.Sampling.Shot(view.Camera, view.Depth, request.Scene.Light.White))];
            return Advanced((Samples: start, Step: 0));

            IO<Progress> Advanced((uint Samples, int Step) reached)
                => from state in Monad.recur(reached, Advance).As()
                   let later = Optional(request.Shown).Filter(_ => state.Samples < goal && state.Step < request.Steps).Map(shown => (shown, Advanced(state)))
                   from frame in aim.Frame(state.Samples, later.IsSome)
                   select new Progress(frame, later);

            K<IO, Next<(uint Samples, int Step), (uint Samples, int Step)>> Advance((uint Samples, int Step) state) {
                bool drawn = state.Step > 0 || state.Samples > 0u;
                bool rests = drawn && (state.Samples >= goal || state.Step >= request.Steps || asked.IsCancellationRequested);
                return (rests ? IO.pure(state) : Step(drawn, Added(state.Samples), planes, shots).Map(total => (Samples: total, Step: state.Step + 1))).Map(next => rests || request.Shown is not null
                    ? Next.Done<(uint Samples, int Step), (uint Samples, int Step)>(next) : Next.Loop<(uint Samples, int Step), (uint Samples, int Step)>(next));
            }
        });

        uint Added(uint held)
            => held is 0u ? 1u : request is { Shown: null, Steps: int.MaxValue } ? goal - held : uint.Min(uint.Clamp(held, 1u, uint.Max(request.Sampling.Step, 1u)), goal - held);

        IO<uint> Step(bool drawn, uint samples, material_picture planes, material_shot[] shots)
            => IO.lift(environment => {
                using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(environment.Token, drawn ? asked : CancellationToken.None);
                return standing.Native.Render(picture, planes, shots, drawn, samples, lighting, request.Pace, status => status switch {
                    scheduling_status.done => Taken(whole: true),
                    scheduling_status.cancelled => Taken(drawn),
                    scheduling_status.timed_out or scheduling_status.interrupted => Abandoned(status),
                    scheduling_status.failed or scheduling_status.invalid or scheduling_status.missing or scheduling_status.unsupported
                        or scheduling_status.out_of_memory or scheduling_status.diverged => unit,
                }, either.Token);
            });

        Unit Taken(bool whole) {
            ignore(_gathering.Filter(held => aim.Gathering.Exists(next => next != held)).Iter(static outgrown => outgrown.Dispose()));
            (_gathering, _drawn) = (aim.Gathering || _gathering, whole ? Some(drawing) : None);
            return unit;
        }

        Unit Abandoned(scheduling_status status) {
            Option<TextureLease> source = _gathering.Filter(_ => aim.Gathering.IsSome);
            ignore((source.ToSeq() + aim.Gathering.ToSeq()).Distinct().Iter(static lease => ignore(lease.Detached())));
            ignore(source.Iter(static lease => lease.Dispose()));
            (_gathering, _drawn) = (aim.Gathering.IsSome ? None : _gathering, None);
            return status is scheduling_status.timed_out ? Detached() : unit;
        }

        Unit Detached() {
            ignore(lighting.Detached());
            ignore(standing.Used.Iter(static program => ignore(program.Pictures.Detached())));
            ignore(standing.Sheets.Values.Iter(static lease => ignore(lease.Detached())));
            return toSeq(picture.Planes.Values).Choose(static plane => plane is TextureLease lease ? Some(lease) : None).Iter(static lease => ignore(lease.Detached()));
        }
    }

    // --- [CLEANUP]

    public void Dispose() {
        ignore(_standing.Iter(static held => {
            held.Native.Dispose();
            ignore(held.Released());
        }));
        ignore(_lighting.Iter(static held => held.Dispose()));
        ignore(_gathering.Iter(static held => held.Dispose()));
        _latest.Dispose();
        _turn.Dispose();
        _library.Dispose();
    }
}

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class NativeScene : IDisposable {
    private readonly MaterialLibrary _library;
    private readonly NativeResource _native;

    private NativeScene(MetalMaterials library, nint scene) {
        _library = library;
        _native = new(scene, static address => MetalMaterials.Interface->scene_destroy((material_scene*)address), library.Native);
    }

    internal (Vector3 Least, Vector3 Most) Bounds => _native.Retained(static address => {
        material_bounds bounds = MetalMaterials.Interface->scene_bounds_read((material_scene*)address);
        return (bounds.least, bounds.most);
    });

    internal static Fin<NativeScene> Stated(
        MetalMaterials library, Option<NativeScene> held, Seq<MaterialProgram> programs, Func<PinnedMemory, Fin<Seq<material_shape>>> shapes, CancellationToken cancellation) {
        using PinnedMemory pins = new();
        Func<Fin<NativeScene>> stated = () => shapes(pins).Bind(rows => {
            material_shape* first = pins.Of<material_shape>(rows.ToArray());
            return NativeCall.Watched(progress: null, (cancelled, _) => held.Match(
                Some: scene => scene._native.Retained(address => library.Called((_, error) =>
                    (MetalMaterials.Interface->scene_edit((material_scene*)address, first, (nuint)rows.Count, cancelled, error), scene), nameof(MaterialScene))),
                None: () => library.Created<material_scene, NativeScene>((native, made, error) =>
                    MetalMaterials.Interface->scene_create(native, first, (nuint)rows.Count, cancelled, made, error), nameof(MaterialScene), made => new NativeScene(library, made))), cancellation);
        });
        return Fault.Unless(programs.ForAll(static program => program.Library is MetalMaterials), MaterialReason.Invalid, nameof(MaterialProgram))
            .Bind(_ => programs.Fold(stated, static (inner, program) => () => program.Design.Bound.Bind(design => design.Retained(() => program.Native.Retained(_ => inner()))))());
    }

    internal Fin<(Camera Camera, DepthRange Depth)> Framed(SceneFraming framing, PixelExtent extent) {
        shading_camera_view view = _native.Retained(address => MetalMaterials.Interface->scene_shot_read((material_scene*)address, framing.Parameters, (float)extent.Width / extent.Height)).view;
        shading_camera_lens lens = view.camera.lens;
        return ViewWindow.Validated(lens.center, lens.size).Map(window => (new Camera(view.camera.view_to_world,
            lens.kind is shading_camera_projection.orthographic ? new LensProjection.Orthographic(extent, window) : new LensProjection.Rectilinear(extent, window), None), DepthRange.Of(view.depth)));
    }

    internal uint Samples(IMTLTexture radiance) => _native.Retained(address => {
        uint samples = MetalMaterials.Interface->scene_samples_read((material_scene*)address, (void*)(nint)radiance.Handle);
        GC.KeepAlive(radiance);
        return samples;
    });

    internal Fin<uint> Render(ScenePicture picture, material_picture stated, material_shot[] shots, bool drawn, uint samples, NativeLighting lighting, WorkPace pace,
        Func<scheduling_status, Unit> ended, CancellationToken stop)
        => stop.IsCancellationRequested ? Errors.Cancelled : NativeCall.Watched(progress: null, (cancelled, _) => lighting.Native.Retained(light => _native.Retained(address => _library.Called((_, error) => {
            material_picture planes = drawn ? stated with { follows = null } : stated;
            foreach (ref material_shot shot in shots.AsSpan()) {
                shot.restarts = picture.Restarts && !drawn ? 1u : 0u;
                if (shot.sampling.method is not material_method.denoised)
                    shot.sampling.samples = samples;
            }

            fixed (material_shot* first = shots) {
                scheduling_status status = MetalMaterials.Interface->scene_render(
                    (material_scene*)address, (material_lighting*)light, first, (nuint)shots.Length, &planes, pace.Parameters, cancelled, error);
                bool holds = status is scheduling_status.done || (drawn && status is scheduling_status.cancelled);
                uint total = holds ? MetalMaterials.Interface->scene_samples_read((material_scene*)address, planes.radiance) : 0u;
                GC.KeepAlive(picture);
                ignore(ended(status));
                return (holds ? scheduling_status.done : status, total);
            }
        }, nameof(ScenePicture)))), stop);

    public void Dispose() => _native.Dispose();
}
