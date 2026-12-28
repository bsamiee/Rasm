using System.ComponentModel;
using System.Runtime.InteropServices;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Metal;
using Rasm.Metal.Textures;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Stages compiled for a GPU, those of a caller's own shader libraries among them, with what draws their materials. Without a device it reads and edits designs, and forms none")]
public sealed unsafe class MetalMaterials : MaterialLibrary {
    private static readonly Lazy<nint> s_interface = new(static () => {
        const string library = "rasm-materials";
        nint image = BundledNativeLibrary.Located(typeof(MetalMaterials).Assembly, library) switch {
            0 => NativeLibrary.Load(library, typeof(MetalMaterials).Assembly, searchPath: null),
            var bundled => bundled,
        };
        return Matched(((delegate* unmanaged<ulong, material_interface*>)NativeLibrary.GetExport(image, nameof(NativeMethods.material_interface_resolve)))(NativeMethods.InterfaceDigest));
    });

    private static readonly Lazy<Fin<MetalMaterials>> s_default = new(static () => Open(Optional(MTLDevice.SystemDefault)).RunSafe());

    private readonly Option<MetalRenderer> _renderer;

    internal static material_interface* Interface => (material_interface*)s_interface.Value;

    public Option<IMTLDevice> Device { get; }

    [Description("Draws this library's materials, for everyone who shares it")]
    public SceneRenderer Scenes { get; }

    private MetalMaterials(NativeResource native, Option<MetalRenderer> renderer, ShaderSources sources) : base(Interface, native, sources) {
        _renderer = renderer;
        Device = renderer.Map(static held => held.Device);
        Scenes = new SceneRenderer(this);
    }

    protected override void Dispose(bool disposing) {
        if (disposing)
            Scenes.Dispose();
        base.Dispose(disposing);
        if (disposing)
            _ = _renderer.Iter(static held => held.Dispose());
    }

    // --- [OPENING]

    [Description("The one for the GPU of this Mac")]
    public static new IO<MetalMaterials> Default => IO.lift(static () => s_default.Value);

    [Description("The one a design belongs to, else the default, which forms designs of any other library")]
    public static new IO<MetalMaterials> For(MaterialDesign design) => design.Library.ToOption().Bind(static library => Optional(library as MetalMaterials)).Match(Some: IO.pure, None: static () => Default);

    [Description("With shader libraries of a caller's own, each with its listing beside it as JSON")]
    public static IO<MetalMaterials> Open(Option<IMTLDevice> device, PipelineFiles? pipelines = null, Seq<string> shaderLibraries = default) {
        PipelineFiles kept = pipelines ?? new();
        return Located((from shaders in use(static () => NativeCall.Shaders(typeof(MetalMaterials).Assembly))
                        from pins in use(static () => new PinnedMemory())
                        from sources in ShaderSources.Read(pins, shaderLibraries, ShaderSources.Of(shaders.PositionPointer, checked((int)shaders.Length), pins, MaterialListing.Source))
                        from library in Library(pins, sources)
                        select library).Bracket());

        IO<MetalMaterials> Library(PinnedMemory pins, ShaderSources sources)
            => (from renderer in device.Match(Some: held => use(MetalRenderer.For(held)).Map(Some), None: static () => IO.pure(Option<MetalRenderer>.None))
                from native in use(Apart(_ => renderer.Match(
                    Some: held => held.Opened((Shaders: sources.Digest, Pipelines: kept), queue => Compiled(pins, sources, queue, held.Textures.NativeRoom))
                        .Map(static cached => new NativeResource(cached.DangerousGetHandle(), static _ => { }, cached)),
                    None: () => Compiled(pins, sources, queue: null, default))))
                select new MetalMaterials(native, renderer, sources)).BracketFail();

        Fin<NativeResource> Compiled(PinnedMemory pins, ShaderSources sources, IMTL4CommandQueue? queue, (nint Function, nint Context) room) {
            scheduling_opening opening = new() {
                archives = Text(kept.Folder), shipped = Text(kept.Shipped), script = Text(kept.Script),
                memory = new scheduling_memory { room = (delegate* unmanaged[Cdecl]<void*, ulong, ulong>)room.Function, context = (void*)room.Context },
            };
            return Opened(Interface, queue is null ? null : (void*)(nint)queue.Handle, pins, sources, &opening);

            sbyte* Text(Option<string> path) => (sbyte*)path.Map(stated => (nint)pins.Text(stated)).IfNone(0);
        }
    }

    // --- [TEXTURES]

    private Fin<TexturePool> Textures => _renderer.Map(static held => held.Textures).ToFin(Fault.Of(MaterialReason.Unsupported, nameof(Device)));

    internal override int LargestSide => _renderer.Map(static held => held.Textures.LargestSide).IfNone(base.LargestSide);

    internal override Fin<SurfaceTexture> Allocated(PixelExtent extent, int lanes, TextureScalar scalar, bool mapped)
        => from textures in Textures
           from lease in mapped ? textures.Mapped(Shape(extent, lanes, scalar)) : textures.Leased(Shape(extent, lanes, scalar))
           select (SurfaceTexture)new MetalTexture(lease);

    internal override Fin<SurfaceTexture> Filled(PixelFrame picture, Option<ColorEncoding> straight)
        => Textures.Bind(textures => textures.Leased(picture, straight)).Map<SurfaceTexture>(static lease => new MetalTexture(lease));

    internal override Fin<SurfaceTexture> Taken(void* texture)
        => Optional(Runtime.GetINativeObject<IMTLTexture>((nint)texture, owns: false)).ToFin(Fault.Of(MaterialReason.Failed, nameof(IMTLTexture)))
            .Map<SurfaceTexture>(static made => MetalTexture.Lent(made));

    internal override void* Address(SurfaceTexture texture, PinnedMemory pins)
        => texture is MetalTexture { Lease.Texture: var held } && Compatible(held.Device).IsSucc ? (void*)(nint)held.Handle : throw Foreign(texture);

    internal override Fin<long> Rows(int width, Seq<int> lanes, int share)
        => from textures in Textures
           from row in PixelExtent.Validated(width, 1)
           from bytes in lanes.Traverse(count => textures.MappedBytes(Shape(row, count, TextureScalar.Float32))).As()
           select long.Min(textures.Available / share / long.Max(1L, bytes.Sum(static count => count)), (long)textures.Device.MaxBufferLength / bytes.Fold(1L, long.Max));

    private static TextureShape Shape(PixelExtent extent, int lanes, TextureScalar scalar) {
        (MTLPixelFormat one, MTLPixelFormat two, MTLPixelFormat four) = scalar switch {
            TextureScalar.Float32 => (MTLPixelFormat.R32Float, MTLPixelFormat.RG32Float, MTLPixelFormat.RGBA32Float),
            TextureScalar.Float16 => (MTLPixelFormat.R16Float, MTLPixelFormat.RG16Float, MTLPixelFormat.RGBA16Float),
            TextureScalar.Uint32 => (MTLPixelFormat.R32Uint, MTLPixelFormat.RG32Uint, MTLPixelFormat.RGBA32Uint),
            TextureScalar.Int32 => (MTLPixelFormat.R32Sint, MTLPixelFormat.RG32Sint, MTLPixelFormat.RGBA32Sint),
            TextureScalar.Uint16 => (MTLPixelFormat.R16Uint, MTLPixelFormat.RG16Uint, MTLPixelFormat.RGBA16Uint),
            TextureScalar.Int16 => (MTLPixelFormat.R16Sint, MTLPixelFormat.RG16Sint, MTLPixelFormat.RGBA16Sint),
            TextureScalar.Uint8 => (MTLPixelFormat.R8Uint, MTLPixelFormat.RG8Uint, MTLPixelFormat.RGBA8Uint),
            TextureScalar.Int8 => (MTLPixelFormat.R8Sint, MTLPixelFormat.RG8Sint, MTLPixelFormat.RGBA8Sint),
            TextureScalar.Unorm16 => (MTLPixelFormat.R16Unorm, MTLPixelFormat.RG16Unorm, MTLPixelFormat.RGBA16Unorm),
            TextureScalar.Unorm8 => (MTLPixelFormat.R8Unorm, MTLPixelFormat.RG8Unorm, MTLPixelFormat.RGBA8Unorm),
        };
        return new(extent, lanes switch { 1 => one, 2 => two, _ => four }, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);
    }

    // --- [DEVICE]

    internal IO<MetalRenderer> Renderer => IO.lift(_renderer.ToFin(Fault.Of(MetalReason.Unsupported, nameof(Device))));

    internal Fin<Unit> Compatible(IMTLDevice device) => Fault.Unless(Device.Exists(held => held.Handle == device.Handle), MetalReason.Invalid, nameof(IMTLDevice));
}
