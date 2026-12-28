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
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Interchange;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PICTURES]

[Description("Textures of one size a scene draws into, one camera beside another from the left. Every plane but the light is optional and shows the first surface that is no clear pane")]
public sealed record ScenePicture([property: Description("Linear light with coverage in alpha")] IMTLTexture Radiance) {
    [Description("Part of the light that the surface shown or a pane before it mirrors, which moves with its image. Gathered as the light is, in a texture of the same kind. A denoised picture has none")] public Option<IMTLTexture> Reflected { get; init; }
    [Description("Shading normal in the scene")] public Option<IMTLTexture> Normals { get; init; }
    [Description("Share of light the surface scatters")] public Option<IMTLTexture> Diffuse { get; init; }
    [Description("Share of light it mirrors straight on")] public Option<IMTLTexture> Specular { get; init; }
    [Description("Distance along the view, as the camera stores it")] public Option<IMTLTexture> Depths { get; init; }
    [Description("Pixels right and down from this picture to the one before. Two lanes more hold the share of its history a pixel keeps and the meters the surface stood farther away then")] public Option<IMTLTexture> Motions { get; init; }
    public Option<IMTLTexture> Roughness { get; init; }
    [Description("Meters from the surface to what a mirror there would show")] public Option<IMTLTexture> Reflections { get; init; }
    [Description("1 where the shape seen changed its material or form since the picture before")] public Option<IMTLTexture> Changes { get; init; }
    [Description("Object or part, material and cut in two 32-bit unsigned channels")] public Option<IMTLTexture> Identities { get; init; }
    [Description("Texture this view was drawn into before, for one that goes through a ring of them. Omit for the same texture. Motion counts from there and a denoised picture keeps its frames, while other light starts anew")] public Option<IMTLTexture> Follows { get; init; }
    [Description("Forgets the samples the light holds, as for a texture whose pixels came from elsewhere")] public bool Restarts { get; init; }

    internal unsafe material_picture Parameters {
        get {
            return new() {
                radiance = (void*)(nint)Radiance.Handle, reflected = Pointer(Reflected), normals = Pointer(Normals), diffuse = Pointer(Diffuse), specular = Pointer(Specular), depths = Pointer(Depths),
                motions = Pointer(Motions), roughness = Pointer(Roughness), reflections = Pointer(Reflections), changes = Pointer(Changes), identities = Pointer(Identities),
                follows = Pointer(Follows),
            };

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
    [Description("Where each camera stood, to hold a framing while the scene moves")] public Seq<SceneCamera.Placed> Cameras { get; }
    [Description("Least and most corner of the scene in meters")] public (Vector3 Least, Vector3 Most) Bounds { get; }

    internal SceneFrame(MetalRenderer renderer, TextureLease picture, uint samples, Seq<SceneCamera.Placed> cameras, (Vector3 Least, Vector3 Most) bounds)
        => (_renderer, Picture, Samples, Cameras, Bounds) = (renderer, picture, samples, cameras, bounds);

    public IO<PixelFrame> Pixels
        => (from floating in IO.lift(Fault.Unless(Picture.Shape.Format is MTLPixelFormat.RGBA32Float, MetalReason.Unsupported, Picture.Shape.Format))
            from held in use(_renderer.Mapped(Picture))
            from frame in IO.lift(() => new PixelFrame(default, held.Shape.Extent, held.Shape.Extent, new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb), pixels => held.Texels<float>().CopyTo(pixels)))
            select frame).Bracket();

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

    [Description("One finished picture, for which nothing is kept")]
    public IO<SceneFrame> Draw(MaterialScene scene, SceneTarget target, WorkPace? pace = null)
        => Apart(Lit(scene.Light, (renderer, lighting) => use(() => new SceneStream(Library, _opened))
            .Bind(stream => stream.Follow(stream.Ask(), renderer, scene, Some(lighting), target, shown: null, pace ?? WorkPace.Shared)).Bracket()))
            .Bind(static frame => IO.lift(frame.ToFin(Errors.Cancelled)));

    [Description("The picture of a subject that is turned, edited or refined. A subject is one picture on screen, so a material shown in two places or sizes is two. It goes on from what the subject already holds, so samples gather until the scene changes, an edit forms again only what it reached, and a lamp that moves leaves the surroundings as they are. A newer call ends this one after the sample under way with the picture it made, and answers none where this one still waited. Each earlier picture goes to `shown`, which keeps it by retaining its lease")]
    public IO<Option<SceneFrame>> Follow(object subject, MaterialScene scene, SceneTarget target, Func<SceneFrame, IO<Unit>>? shown = null, WorkPace? pace = null)
        => (from stream in use(IO.lift(() => Kept(_streams, subject, _ => new SceneStream(Library, _opened))))
            from asked in IO.lift(() => stream.Value.Ask())
            from frame in Apart(Library.Renderer.Bind(renderer => stream.Value.Follow(asked, renderer, scene, None, target, shown, pace ?? WorkPace.Shared)))
            select frame).Bracket();

    [Description("Surroundings of a rig as a scene is lit by them, for kernels of the caller. The maps leave out the sun of a panorama, which comes beside them as a lamp, dark where none stands out")]
    public IO<(metal_environment Environment, metal_light Sun, IMTLTexture Radiance, IMTLTexture Filtered)> Surroundings(SceneLighting light)
        => Apart(Lit(light, static (_, lighting) => IO.lift(() => lighting.Environment)));

    private static IO<T> Apart<T>(IO<T> body) => IO.liftAsync(environment => Task.Run(() => body.RunAsync(environment).AsTask(), environment.Token));

    // --- [LIFETIMES]

    private IO<T> Lit<T>(SceneLighting light, Func<MetalRenderer, NativeLighting, IO<T>> body)
        => (from renderer in Library.Renderer
            from lighting in use(IO.lift(() => Kept(_lightings, light, rig => NativeLighting.Of(Library, renderer.Textures, rig).RunSafe())))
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

internal sealed class SceneStream(MetalMaterials library, Func<MaterialImage, IO<PixelFrame>> opened) : IDisposable {
    private sealed record Standing(NativeScene Native, MaterialScene Scene, HashMap<SceneShape.Contents, ulong> Contents, Seq<MaterialProgram> Used,
        HashMap<MaterialDesign, MaterialProgram> Programs, HashMap<MeshBody, PinnedMesh> Meshes) {
        internal HashMap<MaterialDesign, MaterialProgram> Current => Programs.Filter(static (design, program) => program.Shows(design));

        internal bool Shows(MaterialScene scene) => Scene.StandsAs(scene) && Current.Count == Programs.Count;

        internal Unit Released(HashMap<MaterialDesign, MaterialProgram> programs, HashMap<MeshBody, PinnedMesh> meshes) {
            ignore(toSeq(Programs.Filter((design, program) => !programs.Find(design).Exists(kept => ReferenceEquals(kept, program))).Values).Iter(static program => program.Dispose()));
            return toSeq(Meshes.Filter((body, _) => !meshes.ContainsKey(body)).Values).Iter(static mesh => mesh.Dispose());
        }
    }

    private sealed record Aim(MetalRenderer Renderer, ScenePicture Picture, TextureLease Radiance, bool Lent, Seq<material_shot> Shots, Seq<SceneCamera.Placed> Cameras,
        (Vector3 Least, Vector3 Most) Bounds) {
        internal IO<SceneFrame> Frame(uint samples)
            => (Lent ? IO.lift(() => TextureLease.Lent(Picture.Radiance)) : Renderer.Mapped(Radiance)).Map(lease => new SceneFrame(Renderer, lease, samples, Cameras, Bounds));
    }

    private readonly AsyncSemaphore _turn = new(1);
    private Option<Standing> _standing;
    private Option<NativeLighting> _lighting;
    private Option<TextureLease> _gathering;
    private Option<TextureLease> _outgrown;
    private Option<(MaterialScene Scene, NativeHandle Texture)> _drawn;
    private CancellationTokenSource _latest = new();

    [Description("Token of a new call, which ends when a newer one asks")]
    internal CancellationToken Ask() {
        CancellationTokenSource asked = new();
        CancellationToken token = asked.Token;
        using CancellationTokenSource before = Interlocked.Exchange(ref _latest, asked);
        before.Cancel();
        return token;
    }

    internal IO<Option<SceneFrame>> Follow(
        CancellationToken asked, MetalRenderer renderer, MaterialScene scene, Option<NativeLighting> shared, SceneTarget target, Func<SceneFrame, IO<Unit>>? shown, WorkPace pace)
        => (from turn in use(IO.liftAsync(environment => _turn.EnterAsync(environment.Token)))
            from frame in IO.lift(() => asked.IsCancellationRequested).Bind(replaced => replaced
                ? IO.pure(Option<SceneFrame>.None) : Drawn(asked, renderer, scene, shared, target, shown, pace).Map(Some))
            select frame).Bracket();

    private IO<SceneFrame> Drawn(
        CancellationToken asked, MetalRenderer renderer, MaterialScene scene, Option<NativeLighting> shared, SceneTarget target, Func<SceneFrame, IO<Unit>>? shown, WorkPace pace)
        => from lighting in shared.Match(Some: IO.pure, None: () => Lit(renderer, scene.Light))
           from held in IO.lift(() => _standing.Filter(standing => standing.Shows(scene)))
           from standing in held.Match(Some: IO.pure, None: () => Formed(scene))
           from aim in IO.lift(() => Aimed(renderer, standing.Native, scene, target))
           from samples in Gathered(asked, standing, scene, lighting, aim, shown, pace)
           from frame in aim.Frame(samples)
           select frame;

    private IO<NativeLighting> Lit(MetalRenderer renderer, SceneLighting light)
        => _lighting.Match(
            Some: held => held.Edited(renderer.Textures, light).Map(_ => held),
            None: () => NativeLighting.Of(library, renderer.Textures, light).Map(made => {
                _lighting = Some(made);
                return made;
            }));

    // --- [SHAPES]

    private IO<Standing> Formed(MaterialScene scene)
        => (from known in IO.lift(() => _standing.Map(static held => toSeq(held.Programs.Values).Map(static program => program.Pictures).Strict()).IfNone([]))
            from programs in Kept(_standing.Map(static held => held.Current), scene.Designs, design => MaterialProgram.Compiled(library, design, opened, known))
            from meshes in Kept(_standing.Map(static held => held.Meshes), scene.Meshes, static body => IO.lift(body.Pin))
            from standing in IO.lift(environment => Stated(scene, programs, meshes, environment.Token))
            select standing).BracketFail();

    private static IO<HashMap<TKey, T>> Kept<TKey, T>(Option<HashMap<TKey, T>> before, Seq<TKey> wanted, Func<TKey, IO<T>> open) where TKey : notnull where T : IDisposable
        => wanted.MapM(key => before.Bind(held => held.Find(key)).Match(Some: IO.pure, None: () => use(open(key))).Map(kept => (key, kept))).Map(static rows => toHashMap(rows));

    private Fin<Standing> Stated(MaterialScene scene, HashMap<MaterialDesign, MaterialProgram> programs, HashMap<MeshBody, PinnedMesh> meshes, CancellationToken cancellation) {
        Seq<MaterialProgram> used = scene.Formations.Map(Program).Distinct().Strict();
        Seq<SceneShape.Contents> held = scene.Shapes.Map(static shape => shape.Held).Strict();
        HashMap<SceneShape.Contents, ulong> before = _standing.Map(static standing => standing.Contents).IfNone(HashMap<SceneShape.Contents, ulong>());
        HashMap<SceneShape.Contents, ulong> contents = held.Distinct().Fold((Numbers: HashMap<SceneShape.Contents, ulong>(), Next: before.Values.Fold(0UL, ulong.Max) + 1UL),
            (state, next) => before.Find(next).Match(
                Some: number => state with { Numbers = state.Numbers.Add(next, number) },
                None: () => (state.Numbers.Add(next, state.Next), state.Next + 1UL))).Numbers;
        return NativeScene.Stated(library, _standing.Map(static standing => standing.Native), used,
            pins => [.. scene.Shapes.Map((shape, at) => shape.Parameters(pins, Program, body => meshes[body], scene.Offset(shape), contents[held[at]]))], cancellation)
            .Map(native => {
                ignore(_standing.Iter(standing => standing.Released(programs, meshes)));
                Standing next = new(native, scene, contents, used, programs, meshes);
                (_standing, _drawn) = (Some(next), None);
                return next;
            });

        MaterialProgram Program(MaterialFormation formation) => formation switch { MaterialProgram program => program, MaterialDesign design => programs[design] };
    }

    // --- [PICTURES]

    private Fin<Aim> Aimed(MetalRenderer renderer, NativeScene native, MaterialScene scene, SceneTarget target) {
        int count = int.Max(scene.Cameras.Count, 1);
        (Vector3 Least, Vector3 Most) bounds = native.Bounds;
        return from cameras in Fault.Unless(!scene.Cameras.IsEmpty, MetalReason.Missing, nameof(MaterialScene.Cameras))
               from extent in target switch {
                   PixelExtent stated => Fin.Succ(stated),
                   ScenePicture { Radiance: var radiance } => PixelExtent.Validated((int)radiance.Width / count, (int)radiance.Height),
               }
               from views in scene.Cameras.Traverse(camera => View(native, camera, bounds, extent)).As()
               from placed in scene.Cameras.Zip(views).Traverse(row => SceneCamera.Placed.Of(row.First, row.Second, extent)).As()
               from radiance in target switch {
                   PixelExtent => PixelExtent.Validated(extent.Width * count, extent.Height).Bind(size => Gathering(renderer, size, scene.Sampling.Method)),
                   ScenePicture picture => TextureLease.Lent(picture.Radiance),
               }
               select new Aim(renderer, target is ScenePicture given ? given : new ScenePicture(radiance.Texture) { Follows = _outgrown.Map(static held => held.Texture) }, radiance, target is ScenePicture,
                   views.Map(scene.Sampling.Shot).Strict(), placed.Strict(), bounds);
    }

    private static Fin<shading_camera_view> View(NativeScene native, SceneCamera camera, (Vector3 Least, Vector3 Most) bounds, PixelExtent extent)
        => camera switch {
            SceneCamera.Framed framed => Fin.Succ(native.View(framed.Parameters, extent)),
            SceneCamera.Placed placed => Fault.Unless(placed.Camera.Focus.IsNone, MetalReason.Unsupported, nameof(Camera.Focus)).Map(_ => placed.Parameters(bounds)),
        };

    private Fin<TextureLease> Gathering(MetalRenderer renderer, PixelExtent size, SceneMethod method) {
        TextureShape shape = method is SceneMethod.Denoised
            ? new(size, MTLPixelFormat.RGBA16Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget)
            : new(size, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);
        return _gathering.Filter(held => held.Shape == shape).Match(Some: Fin.Succ, None: () => renderer.Textures.Leased(shape).Map(made => {
            ignore(made.Detached());
            ignore(_outgrown.Iter(static held => held.Dispose()));
            (_outgrown, _gathering) = (_gathering, Some(made));
            return made;
        }));
    }

    private IO<uint> Gathered(
        CancellationToken asked, Standing standing, MaterialScene scene, NativeLighting lighting, Aim aim, Func<SceneFrame, IO<Unit>>? shown, WorkPace pace) {
        uint whole = scene.Sampling.Samples;
        uint goal = scene.Sampling.Method is SceneMethod.Denoised moving ? moving.Settled : whole;
        NativeHandle texture = aim.Picture.Radiance.Handle;
        return from start in IO.lift(() => {
            bool follows = !aim.Picture.Restarts && _drawn.Exists(last => last.Texture == texture && last.Scene.GathersWith(scene));
            _drawn = None;
            return follows ? standing.Native.Samples(aim.Picture.Radiance) : 0u;
        })
               from held in Enumerable.InfiniteSequence(0, 1).FoldWhileM((Samples: start, Drawn: start > 0u), (state, _) => state.Drawn && (state.Samples >= goal || asked.IsCancellationRequested)
                   ? IO.pure(Next.Done<(uint Samples, bool Drawn), (uint Samples, bool Drawn)>(state))
                   : Step(state.Drawn, Added(state.Samples))
                       .Bind(total => (total < goal ? Shown(total) : unitIO).Map(_ => Next.Loop<(uint Samples, bool Drawn), (uint Samples, bool Drawn)>((total, true)))))
               select held.Samples;

        uint Added(uint held)
            => scene.Sampling.Method is SceneMethod.Denoised ? whole
                : held is 0u ? 1u
                : shown is null ? goal - held
                : uint.Min(uint.Clamp(held, 1u, uint.Max(scene.Sampling.Step, 1u)), goal - held);

        IO<uint> Step(bool drawn, uint samples)
            => IO.lift(environment => {
                using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(environment.Token, drawn ? asked : CancellationToken.None);
                return standing.Native.Render(drawn ? aim.Picture with { Follows = None } : aim.Picture, [.. aim.Shots.Map(shot => shot with {
                    sampling = shot.sampling with { samples = samples }, restarts = aim.Picture.Restarts && !drawn ? 1u : 0u,
                })], lighting, pace, either.Token).Map(total => {
                    ignore(_outgrown.Iter(static held => held.Dispose()));
                    (_outgrown, _drawn) = (None, Some((scene, texture)));
                    return total;
                });
            }).Catch(static error => error.HasReason(MaterialReason.Stalled), error =>
                IO.lift(() => (lighting.Detached(), standing.Used.Iter(static program => ignore(program.Pictures.Detached())))) >> IO.fail<uint>(error));

        IO<Unit> Shown(uint samples) => shown is null ? unitIO : use(aim.Frame(samples)).Bind(shown).Bracket();
    }

    public void Dispose() {
        ignore(_standing.Iter(static held => {
            held.Native.Dispose();
            ignore(held.Released(HashMap<MaterialDesign, MaterialProgram>(), HashMap<MeshBody, PinnedMesh>()));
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

    private NativeScene(MetalMaterials library, nint scene)
        => (_library, _native) = (library, new NativeResource(scene, static address => MetalMaterials.Interface->scene_destroy((material_scene*)address), library.Native));

    public void Dispose() => _native.Dispose();

    internal static Fin<NativeScene> Stated(
        MetalMaterials library, Option<NativeScene> held, Seq<MaterialProgram> programs, Func<PinnedMemory, material_shape[]> shapes, CancellationToken cancellation) {
        using PinnedMemory pins = new();
        Func<Fin<NativeScene>> stated = () => {
            material_shape[] rows = shapes(pins);
            material_shape* first = pins.Of<material_shape>(rows);
            return NativeCall.Watched(cancellation, progress: null, (cancelled, _) => held.Match(
                Some: scene => scene._native.Retained(address => library.Called((_, error) =>
                    (MetalMaterials.Interface->scene_edit((material_scene*)address, first, (nuint)rows.Length, cancelled, error), scene), nameof(MaterialScene))),
                None: () => library.Created((native, error) => {
                    material_scene* made = null;
                    return (MetalMaterials.Interface->scene_create(native, first, (nuint)rows.Length, cancelled, &made, error), (nint)made);
                }, nameof(MaterialScene), made => new NativeScene(library, made))));
        };
        return programs.Fold(stated, static (inner, program) => () => program.Design.Bound.Bind(design => design.Retained(() => program.Native.Retained(_ => inner()))))();
    }

    internal (Vector3 Least, Vector3 Most) Bounds => _native.Retained(static address => {
        material_bounds bounds = MetalMaterials.Interface->scene_bounds_read((material_scene*)address);
        return (bounds.least, bounds.most);
    });

    internal shading_camera_view View(material_view view, PixelExtent extent)
        => _native.Retained(address => MetalMaterials.Interface->scene_shot_read((material_scene*)address, view, (float)extent.Width / extent.Height)).view;

    internal uint Samples(IMTLTexture radiance) => _native.Retained(address => MetalMaterials.Interface->scene_samples_read((material_scene*)address, (void*)(nint)radiance.Handle));

    [Description("Samples the picture holds afterwards, whole ones also where the call was stopped")]
    internal Fin<uint> Render(ScenePicture picture, material_shot[] shots, NativeLighting lighting, WorkPace pace, CancellationToken stop)
        => NativeCall.Watched(stop, progress: null, (cancelled, _) => lighting.Native.Retained(light => _native.Retained(address => _library.Called((_, error) => {
            material_picture planes = picture.Parameters;
            fixed (material_shot* first = shots) {
                material_status status = MetalMaterials.Interface->scene_render(
                    (material_scene*)address, (material_lighting*)light, first, (nuint)shots.Length, &planes, pace.Parameters, cancelled, error);
                bool holds = status is material_status.done or material_status.cancelled;
                uint samples = holds ? MetalMaterials.Interface->scene_samples_read((material_scene*)address, planes.radiance) : 0u;
                GC.KeepAlive(picture);
                return (holds ? material_status.done : status, samples);
            }
        }, nameof(ScenePicture)))));
}
