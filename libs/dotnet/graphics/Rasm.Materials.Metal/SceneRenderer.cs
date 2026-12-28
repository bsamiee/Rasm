using System.ComponentModel;
using System.Numerics;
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
using Rasm.Materials.Interchange;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PICTURES]

[Description("Textures of one size a scene draws into, one camera beside another from the left")]
public sealed record ScenePicture([property: Description("Linear light with coverage in alpha")] IMTLTexture Radiance) {
    [Description("""
        Planes a scene draws beside its light, each showing the first surface that is no clear pane: the shading normal in the scene, the shares of light it scatters and mirrors straight on, its roughness and its distance along the view.
        Motion is in pixels right and down from this picture to the one before, with two more lanes for the share of its history a pixel keeps and the meters the surface stood farther away then.
        The hit distance is in meters from the surface to what a mirror there would show, and the reactive plane is 1 where the shape seen changed its material or form since the picture before.
        Two 32-bit unsigned channels name the object with its part, and the material with its cut
        """)]
    public static Seq<PlaneRole> Drawn { get; } = [
        PlaneRole.Normal, PlaneRole.DiffuseAlbedo, PlaneRole.SpecularAlbedo, PlaneRole.Roughness, PlaneRole.Depth, PlaneRole.Motion, PlaneRole.SpecularHitDistance, PlaneRole.Reactive, PlaneRole.ObjectId,
    ];

    [Description("Textures for any of the planes a scene draws. The same dictionary guides the frame an effect draws over the light")] public FrozenDictionary<PlaneRole, FrameTexture> Planes { get; init; } = FrozenDictionary<PlaneRole, FrameTexture>.Empty;
    [Description("What the depth plane stores. Omit for a range that holds the whole scene")] public Option<DepthRange> Depth { get; init; }
    [Description("Part of the light that the surface shown or a pane before it mirrors, which moves with its image. Gathered as the light is, in a texture of the same kind. A denoised picture has none")] public Option<IMTLTexture> Reflected { get; init; }
    [Description("Texture this view was drawn into before, for one that goes through a ring of them. Omit for the same texture. Motion counts from there and a denoised picture keeps its frames, while other light starts anew")] public Option<IMTLTexture> Follows { get; init; }
    [Description("Forgets the samples the light holds, as for a texture whose pixels came from elsewhere")] public bool Restarts { get; init; }

    [Description("Its light as a view of any other camera lays it over the same surfaces, for a scene of one camera drawn with its depths. The frame is the one that drew it")]
    public Fin<SurfaceLight> From(SceneFrame frame) {
        return from view in frame.Views is [var only] ? Fin.Succ(only) : Fault.Of(MetalReason.Unsupported, frame.Views.Count)
               from depths in Plane(PlaneRole.Depth).ToFin(Fault.Of(MetalReason.Missing, PlaneRole.Depth))
               select new SurfaceLight(Picture.Of(TextureLease.Lent(Radiance), new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb)), view.Camera, depths) {
                   Coding = view.Depth, Identities = Plane(PlaneRole.ObjectId),
               };

        Option<Picture> Plane(PlaneRole role) => Planes.TryGetValue(role, out FrameTexture held) ? Some(Picture.Of(TextureLease.Lent(held.Texture), new PixelContent.Values())) : None;
    }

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
}

[Description("Size of the picture each camera takes, or textures of the caller")]
public readonly union SceneTarget(PixelExtent, ScenePicture);

[Description("A picture of a scene, which stays as it is while the scene is drawn on")]
public sealed class SceneFrame : IDisposable {
    private readonly MetalRenderer _renderer;

    [Description("Linear light with coverage in alpha, one camera beside another from the left")] public TextureLease Picture { get; }
    [Description("Samples every pixel holds. A denoised picture counts those it gathered at rest")] public uint Samples { get; }
    [Description("Where each camera stood, to hold a framing while the scene moves, and what its depth plane stores")] public Seq<(Camera Camera, DepthRange Depth)> Views { get; }
    [Description("Least and most corner of the scene in meters")] public (Vector3 Least, Vector3 Most) Bounds { get; }

    internal SceneFrame(MetalRenderer renderer, TextureLease picture, uint samples, Seq<(Camera Camera, DepthRange Depth)> views, (Vector3 Least, Vector3 Most) bounds)
        => (_renderer, Picture, Samples, Views, Bounds) = (renderer, picture, samples, views, bounds);

    public IO<PixelFrame> Pixels
        => Read(held => new PixelFrame(default, held.Shape.Extent, held.Shape.Extent, new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb), pixels => held.Texels<float>().CopyTo(pixels)));

    [Description("Writes its pixels, four numbers each from the top left, into memory of the caller, so whoever shows every frame keeps one buffer")]
    public IO<Unit> CopyTo(Memory<float> pixels) => Read(held => fun(() => held.Texels<float>().CopyTo(pixels.Span))());

    private IO<T> Read<T>(Func<TextureLease, T> read)
        => (from floating in IO.lift(Fault.Unless(Picture.Shape.Format is MTLPixelFormat.RGBA32Float, MetalReason.Unsupported, Picture.Shape.Format))
            from held in use(_renderer.Mapped(Picture))
            from value in IO.lift(() => read(held))
            select value).Bracket();

    public void Dispose() => Picture.Dispose();
}

// --- [RENDERING]

[Description("Draws scenes on the device of a library, off the calling thread. A design is compiled once and a light made once for as long as a scene uses them")]
public sealed class SceneRenderer : IDisposable {
    private const int LeastKept = 3;
    private const int Lightings = 4;

    private readonly IScopedCache<object, SceneStream> _streams;
    private readonly IScopedCache<SceneLighting, NativeLighting> _lightings = new ConcurrentLruBuilder<SceneLighting, NativeLighting>().WithCapacity(Lightings).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly Func<MaterialImage, IO<PixelFrame>> _opened;
    private volatile bool _closed;

    public MetalMaterials Library { get; }

    [Description("A renderer apart from the one its library shares, for more subjects or another reader. Of the subjects followed, the ones used last keep what they formed, and another forms again when it returns. Pictures designs name are read from their files unless a reader is given")]
    public SceneRenderer(MetalMaterials library, int subjects = 8, Func<MaterialImage, IO<PixelFrame>>? opened = null) {
        (Library, _opened) = (library, opened ?? (static image => image.Open()));
        _streams = new ConcurrentLruBuilder<object, SceneStream>().WithCapacity(int.Max(subjects, LeastKept)).AsScopedCache().WithAtomicGetOrAdd().Build();
    }

    [Description("Whether this device draws every shape by every method. One shaded plane is drawn on all of them")]
    public unsafe bool Supported => Library.Native.Retained(static address => MetalMaterials.Interface->scene_supported((material_library*)address));

    // --- [DRAWING]

    [Description("One finished picture, for which nothing is kept. A still unless its sampling is stated")]
    public IO<SceneFrame> Draw(MaterialScene scene, SceneTarget target, SceneSampling? sampling = null, WorkPace? pace = null, Func<SceneFrame, IO<Unit>>? shown = null)
        => Apart(Lit(scene.Light, (renderer, lighting) => use(() => new SceneStream(Library, _opened))
            .Bind(stream => stream.Follow(stream.Ask(), new(renderer, scene, target, sampling ?? new(), pace ?? WorkPace.Shared) { Lighting = Some(lighting), Shown = shown })).Bracket()))
            .Bind(static frame => IO.lift(frame.ToFin(Errors.Cancelled)));

    [Description("The picture of a subject that is turned, edited or refined, as a moving one unless its sampling is stated. A subject is one picture on screen, so a material shown in two places or sizes is two. It goes on from what the subject already holds, so samples gather until the scene changes, an edit forms again only what it reached, and a lamp that moves leaves the surroundings as they are. A newer call ends this one after the sample under way with the picture it made, and answers none where this one still waited. Each earlier picture goes to `shown`, which keeps it by retaining its lease. A host with a loop of its own states how many pictures a call draws before it answers, and calls again for the next")]
    public IO<Option<SceneFrame>> Follow(object subject, MaterialScene scene, SceneTarget target, Func<SceneFrame, IO<Unit>>? shown = null, SceneSampling? sampling = null, WorkPace? pace = null, int steps = int.MaxValue)
        => (from stream in use(IO.lift(() => Kept(_streams, subject, _ => new SceneStream(Library, _opened))))
            from asked in IO.lift(() => stream.Value.Ask())
            from frame in Apart(Library.Renderer.Bind(renderer => stream.Value.Follow(asked, new(renderer, scene, target, sampling ?? SceneSampling.Moving, pace ?? WorkPace.Shared) { Shown = shown, Steps = steps })))
            select frame).Bracket();

    [Description("Surroundings of a rig as a scene is lit by them, for kernels of the caller. The maps leave out the sun of a panorama, which comes beside them as a lamp, dark where none stands out")]
    public IO<(shading_light_environment Environment, shading_light Sun, IMTLTexture Radiance, IMTLTexture Filtered)> Surroundings(SceneLighting light)
        => Apart(Lit(light, static (_, lighting) => IO.lift(() => lighting.Environment)));

    private static IO<T> Apart<T>(IO<T> body) => IO.liftAsync(environment => Task.Run(() => body.RunAsync(environment).AsTask(), environment.Token));

    // --- [LIFETIMES]

    private IO<T> Lit<T>(SceneLighting light, Func<MetalRenderer, NativeLighting, IO<T>> body)
        => (from renderer in Library.Renderer
            from lighting in use(IO.lift(() => Kept(_lightings, light, rig => NativeLighting.Of(Library, renderer, rig).RunSafe())))
            from value in body(renderer, lighting.Value)
            select value).Bracket();

    private Fin<Lifetime<T>> Kept<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<TKey, Fin<T>> open) where TKey : notnull where T : IDisposable
        => _closed ? Error.New(new ObjectDisposedException(nameof(SceneRenderer)))
            : Try.lift(() => cache.ScopedGetOrAdd(key, static (missing, make) => new Scoped<T>(make(missing).ThrowIfFail()), open)).Run().Map(held => {
                ignore(_closed ? fun(cache.Clear)() : unit);
                return held;
            });

    [Description("Lets go of every subject. A picture under way still ends")]
    public void Dispose() {
        _closed = true;
        _streams.Clear();
        _lightings.Clear();
    }
}

internal sealed record SceneRequest(MetalRenderer Renderer, MaterialScene Scene, SceneTarget Target, SceneSampling Sampling, WorkPace Pace) {
    [Description("Lighting shared with other pictures. None for one of the stream, which follows a lamp that moves")]
    internal Option<NativeLighting> Lighting { get; init; }

    internal Func<SceneFrame, IO<Unit>>? Shown { get; init; }

    internal int Steps { get; init; } = int.MaxValue;
}

internal sealed class SceneStream(MetalMaterials library, Func<MaterialImage, IO<PixelFrame>> opened) : IDisposable {
    private sealed record Standing(NativeScene Native, MaterialScene Scene, HashMap<SceneShape.Contents, ulong> Contents, Seq<MaterialProgram> Used,
        HashMap<MaterialDesign, MaterialProgram> Programs, HashMap<MeshBody, PinnedMesh> Meshes, HashMap<SceneForm.Positions, TextureLease> Sheets) {
        internal HashMap<MaterialDesign, MaterialProgram> Current => Programs.Filter(static (design, program) => program.Shows(design));

        internal bool Shows(MaterialScene scene) => Scene.StandsAs(scene) && Current.Count == Programs.Count;

        internal Unit Released(HashMap<MaterialDesign, MaterialProgram> programs = default, HashMap<MeshBody, PinnedMesh> meshes = default, HashMap<SceneForm.Positions, TextureLease> sheets = default) {
            ignore(toSeq(Sheets.Filter((sheet, _) => !sheets.ContainsKey(sheet)).Values).Iter(static lease => lease.Dispose()));
            ignore(toSeq(Programs.Filter((design, program) => !programs.Find(design).Exists(kept => ReferenceEquals(kept, program))).Values).Iter(static program => program.Dispose()));
            return toSeq(Meshes.Filter((body, _) => !meshes.ContainsKey(body)).Values).Iter(static mesh => mesh.Dispose());
        }
    }

    private sealed record Aim(MetalRenderer Renderer, ScenePicture Picture, Option<TextureLease> Gathering, Seq<(Camera Camera, DepthRange Depth)> Views, (Vector3 Least, Vector3 Most) Bounds) {
        internal IO<SceneFrame> Frame(uint samples)
            => Gathering.Match(Some: Renderer.Mapped, None: () => IO.lift(() => TextureLease.Lent(Picture.Radiance))).Map(lease => new SceneFrame(Renderer, lease, samples, Views, Bounds));
    }

    private readonly AsyncSemaphore _turn = new(1);
    private Option<Standing> _standing;
    private Option<NativeLighting> _lighting;
    private Option<TextureLease> _gathering;
    private Option<TextureLease> _outgrown;
    private Option<(MaterialScene Scene, SceneSampling Sampling, NativeHandle Texture)> _drawn;
    private CancellationTokenSource _latest = new();

    [Description("Token of a new call, which ends when a newer one asks")]
    internal CancellationToken Ask() {
        CancellationTokenSource asked = new();
        CancellationToken token = asked.Token;
        using CancellationTokenSource before = Interlocked.Exchange(ref _latest, asked);
        before.Cancel();
        return token;
    }

    internal IO<Option<SceneFrame>> Follow(CancellationToken asked, SceneRequest request)
        => (from turn in use(IO.liftAsync(environment => _turn.EnterAsync(environment.Token)))
            from frame in IO.lift(() => asked.IsCancellationRequested).Bind(replaced => replaced ? IO.pure(Option<SceneFrame>.None) : Drawn(asked, request).Map(Some))
            select frame).Bracket();

    private IO<SceneFrame> Drawn(CancellationToken asked, SceneRequest request)
        => from lighting in request.Lighting.Match(Some: IO.pure, None: () => Lit(request.Renderer, request.Scene.Light))
           from held in IO.lift(() => _standing.Filter(standing => standing.Shows(request.Scene)))
           from standing in held.Match(Some: IO.pure, None: () => Formed(request.Renderer, request.Scene))
           from aim in IO.lift(() => Aimed(standing.Native, request))
           from samples in Gathered(asked, standing, lighting, aim, request)
           from frame in aim.Frame(samples)
           select frame;

    private IO<NativeLighting> Lit(MetalRenderer renderer, SceneLighting light)
        => _lighting.Match(
            Some: held => held.Edited(light).Map(_ => held),
            None: () => NativeLighting.Of(library, renderer, light).Map(made => {
                _lighting = Some(made);
                return made;
            }));

    // --- [SHAPES]

    private IO<Standing> Formed(MetalRenderer renderer, MaterialScene scene)
        => (from known in IO.lift(() => _standing.Map(static held => toSeq(held.Programs.Values).Map(static program => program.Pictures).Strict()).IfNone([]))
            from programs in Kept(_standing.Map(static held => held.Current), scene.Designs, design => MaterialProgram.Compiled(library, design, opened, known))
            from meshes in Kept(_standing.Map(static held => held.Meshes), scene.Meshes, static body => IO.lift(body.Pin))
            from sheets in Kept(_standing.Map(static held => held.Sheets), scene.Sheets, sheet => NativeLighting.Leased(renderer, sheet.Meters, positions: true))
            from standing in IO.lift(environment => Stated(scene, programs, meshes, sheets, environment.Token))
            select standing).BracketFail();

    private static IO<HashMap<TKey, T>> Kept<TKey, T>(Option<HashMap<TKey, T>> before, Seq<TKey> wanted, Func<TKey, IO<T>> open) where TKey : notnull where T : IDisposable
        => wanted.MapM(key => before.Bind(held => held.Find(key)).Match(Some: IO.pure, None: () => use(open(key))).Map(kept => (key, kept))).Map(static rows => toHashMap(rows));

    private Fin<Standing> Stated(MaterialScene scene, HashMap<MaterialDesign, MaterialProgram> programs, HashMap<MeshBody, PinnedMesh> meshes,
        HashMap<SceneForm.Positions, TextureLease> sheets, CancellationToken cancellation) {
        Seq<MaterialProgram> used = scene.Formations.Map(Program).Distinct().Strict();
        Seq<SceneShape.Contents> held = scene.Shapes.Map(static shape => shape.Held).Strict();
        HashMap<SceneShape.Contents, ulong> before = _standing.Map(static standing => standing.Contents).IfNone(HashMap<SceneShape.Contents, ulong>());
        HashMap<SceneShape.Contents, ulong> contents = held.Distinct().Fold((Numbers: HashMap<SceneShape.Contents, ulong>(), Next: before.Values.Fold(0UL, ulong.Max) + 1UL),
            (state, next) => before.Find(next).Match(
                Some: number => state with { Numbers = state.Numbers.Add(next, number) },
                None: () => (state.Numbers.Add(next, state.Next), state.Next + 1UL))).Numbers;
        return NativeScene.Stated(library, _standing.Map(static standing => standing.Native), used,
            pins => [.. scene.Shapes.Map((shape, at) => shape.Parameters(pins, Program, meshes, sheets, scene.Offset(shape), contents[held[at]]))], cancellation)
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

        MaterialProgram Program(MaterialFormation formation) => formation switch { MaterialProgram program => program, MaterialDesign design => programs[design] };
    }

    // --- [PICTURES]

    private Fin<Aim> Aimed(NativeScene native, SceneRequest request) {
        Seq<SceneCamera> cameras = request.Scene.Cameras;
        (Vector3 Least, Vector3 Most) bounds = native.Bounds;
        return Fault.Unless(!cameras.IsEmpty, MetalReason.Missing, nameof(MaterialScene.Cameras)).Bind(_ => request.Target switch {
            PixelExtent extent =>
                from views in Views(extent)
                from size in PixelExtent.Validated(extent.Width * cameras.Count, extent.Height)
                from gathering in Gathering(request.Renderer, size)
                select new Aim(request.Renderer, new ScenePicture(gathering.Texture) { Follows = _outgrown.Map(static held => held.Texture) }, Some(gathering), views, bounds),
            ScenePicture picture =>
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
        => _gathering.Filter(held => held.Shape.Extent == size).Match(Some: Fin.Succ, None: () => renderer.Textures.Leased(new TextureShape(size, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite)).Map(made => {
            ignore(made.Detached());
            ignore(_outgrown.Iter(static held => held.Dispose()));
            (_outgrown, _gathering) = (_gathering, Some(made));
            return made;
        }));

    private IO<uint> Gathered(CancellationToken asked, Standing standing, NativeLighting lighting, Aim aim, SceneRequest request) {
        SceneSampling sampling = request.Sampling;
        (uint goal, bool moves) = (sampling.Samples, sampling.Method is SceneMethod.Denoised);
        (MaterialScene Scene, SceneSampling Sampling, NativeHandle Texture) drawing = (request.Scene, sampling.Gathering, aim.Picture.Radiance.Handle);
        Seq<material_shot> shots = aim.Views.Map(view => sampling.Shot(view.Camera.Metric() with { depth = view.Depth.Parameters(view.Camera.Lens) }, request.Scene.Light.White) with {
            focus = view.Camera.Focus.Map(static focus => focus.Parameters()).IfNone(default(imaging_lens_focus)),
        }).Strict();
        return from start in IO.lift(() => {
            bool follows = !aim.Picture.Restarts && _drawn == Some(drawing);
            _drawn = None;
            return follows ? standing.Native.Samples(aim.Picture.Radiance) : 0u;
        })
               from held in Enumerable.InfiniteSequence(0, 1).FoldWhileM((Samples: start, Drawn: start > 0u), (state, step) => state.Drawn && (state.Samples >= goal || step >= request.Steps || asked.IsCancellationRequested)
                   ? IO.pure(Next.Done<(uint Samples, bool Drawn), (uint Samples, bool Drawn)>(state))
                   : Step(state.Drawn, Added(state.Samples))
                       .Bind(total => (total < goal ? Shown(total) : unitIO).Map(_ => Next.Loop<(uint Samples, bool Drawn), (uint Samples, bool Drawn)>((total, true)))))
               select held.Samples;

        uint Added(uint held)
            => held is 0u ? 1u : request is { Shown: null, Steps: int.MaxValue } ? goal - held : uint.Min(uint.Clamp(held, 1u, uint.Max(sampling.Step, 1u)), goal - held);

        IO<uint> Step(bool drawn, uint samples)
            => IO.lift(environment => {
                using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(environment.Token, drawn ? asked : CancellationToken.None);
                return standing.Native.Render(drawn ? aim.Picture with { Follows = None } : aim.Picture, [.. shots.Map(shot => shot with {
                    sampling = moves ? shot.sampling : shot.sampling with { samples = samples }, restarts = aim.Picture.Restarts && !drawn ? 1u : 0u,
                })], lighting, request.Pace, either.Token).Map(total => {
                    ignore(_outgrown.Iter(static held => held.Dispose()));
                    (_outgrown, _drawn) = (None, Some(drawing));
                    return total;
                });
            }).Catch(static error => error.HasReason(MaterialReason.Stalled), error =>
                IO.lift(() => (lighting.Detached(), standing.Used.Iter(static program => ignore(program.Pictures.Detached())),
                    toSeq(standing.Sheets.Values).Iter(static lease => ignore(lease.Detached())))) >> IO.fail<uint>(error));

        IO<Unit> Shown(uint samples) => request.Shown is { } shown ? use(aim.Frame(samples)).Bind(shown).Bracket() : unitIO;
    }

    public void Dispose() {
        ignore(_standing.Iter(static held => {
            held.Native.Dispose();
            ignore(held.Released());
        }));
        ignore(_lighting.Iter(static held => held.Dispose()));
        ignore((_gathering.ToSeq() + _outgrown.ToSeq()).Iter(static held => held.Dispose()));
        _latest.Dispose();
        _turn.Dispose();
    }
}

internal sealed unsafe class NativeScene : IDisposable {
    private readonly MaterialLibrary _library;
    private readonly NativeResource _native;

    private NativeScene(MetalMaterials library, nint scene) {
        _library = library;
        _native = new(scene, static address => MetalMaterials.Interface->scene_destroy((material_scene*)address), library.Native);
    }

    public void Dispose() => _native.Dispose();

    internal static Fin<NativeScene> Stated(
        MetalMaterials library, Option<NativeScene> held, Seq<MaterialProgram> programs, Func<PinnedMemory, material_shape[]> shapes, CancellationToken cancellation) {
        using PinnedMemory pins = new();
        Func<Fin<NativeScene>> stated = () => {
            material_shape[] rows = shapes(pins);
            material_shape* first = pins.Of<material_shape>(rows);
            return NativeCall.Watched(progress: null, (cancelled, _) => held.Match(
                Some: scene => scene._native.Retained(address => library.Called((_, error) =>
                    (MetalMaterials.Interface->scene_edit((material_scene*)address, first, (nuint)rows.Length, cancelled, error), scene), nameof(MaterialScene))),
                None: () => library.Created((native, error) => {
                    material_scene* made = null;
                    return (MetalMaterials.Interface->scene_create(native, first, (nuint)rows.Length, cancelled, &made, error), (nint)made);
                }, nameof(MaterialScene), made => new NativeScene(library, made))), cancellation);
        };
        return programs.Fold(stated, static (inner, program) => () => program.Design.Bound.Bind(design => design.Retained(() => program.Native.Retained(_ => inner()))))();
    }

    internal (Vector3 Least, Vector3 Most) Bounds => _native.Retained(static address => {
        material_bounds bounds = MetalMaterials.Interface->scene_bounds_read((material_scene*)address);
        return (bounds.least, bounds.most);
    });

    internal Fin<(Camera Camera, DepthRange Depth)> Framed(SceneFraming framing, PixelExtent extent) {
        shading_camera_view view = _native.Retained(address => MetalMaterials.Interface->scene_shot_read((material_scene*)address, framing.Parameters, (float)extent.Width / extent.Height)).view;
        shading_camera_lens lens = view.camera.lens;
        return ViewWindow.Validated(lens.center, lens.size).Map(window => (new Camera(view.camera.view_to_world,
            lens.kind is shading_camera_projection.orthographic ? new LensProjection.Orthographic(extent, window) : new LensProjection.Rectilinear(extent, window), None), DepthRange.Of(view.depth)));
    }

    internal uint Samples(IMTLTexture radiance) => _native.Retained(address => MetalMaterials.Interface->scene_samples_read((material_scene*)address, (void*)(nint)radiance.Handle));

    [Description("Samples the picture holds afterwards, whole ones also where the call was stopped")]
    internal Fin<uint> Render(ScenePicture picture, material_shot[] shots, NativeLighting lighting, WorkPace pace, CancellationToken stop)
        => picture.Parameters.Bind(stated => NativeCall.Watched(progress: null, (cancelled, _) => lighting.Native.Retained(light => _native.Retained(address => _library.Called((_, error) => {
            material_picture planes = stated;
            fixed (material_shot* first = shots) {
                material_status status = MetalMaterials.Interface->scene_render(
                    (material_scene*)address, (material_lighting*)light, first, (nuint)shots.Length, &planes, pace.Parameters, cancelled, error);
                bool holds = status is material_status.done or material_status.cancelled;
                uint samples = holds ? MetalMaterials.Interface->scene_samples_read((material_scene*)address, planes.radiance) : 0u;
                GC.KeepAlive(picture);
                return (holds ? material_status.done : status, samples);
            }
        }, nameof(ScenePicture)))), stop));
}
