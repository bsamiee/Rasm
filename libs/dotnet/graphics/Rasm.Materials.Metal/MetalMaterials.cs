using System.ComponentModel;
using System.IO.Hashing;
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
using Rasm.Storage.Digests;
using Rasm.Traversals;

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
    public Seq<string> ShaderLibraries { get; }

    [Description("Draws this library's materials, for everyone who shares it")]
    public SceneRenderer Scenes { get; }

    private MetalMaterials(NativeResource native, Option<MetalRenderer> renderer, UInt128 shaders, Seq<string> shaderLibraries, MaterialListing listing)
        : base(Interface, new NativeResource(native.DangerousGetHandle(), static _ => { }, native), listing,
            new XxHash128().Id(typeof(MetalMaterials).Assembly.ManifestModule.ModuleVersionId).Integer(shaders).GetCurrentHashAsUInt128()) {
        ignore(renderer.IsNone ? fun(native.Dispose)() : unit);
        (_renderer, Device) = (renderer, renderer.Map(static held => held.Device));
        (ShaderLibraries, Scenes) = (shaderLibraries, new SceneRenderer(this));
    }

    private protected override void Release() {
        Scenes.Dispose();
        base.Release();
        _ = _renderer.Iter(static held => held.Dispose());
    }

    // --- [OPENING]

    [Description("The one for the GPU of this Mac")]
    public static new IO<MetalMaterials> Default => IO.lift(static () => s_default.Value);

    [Description("The one a design belongs to, else the default, which forms designs of any other library")]
    public static IO<MetalMaterials> For(MaterialDesign design) => design.Library.ToOption().Bind(static library => Optional(library as MetalMaterials)).Match(Some: IO.pure, None: static () => Default);

    public static IO<MetalMaterials> Open(Option<IMTLDevice> device, PipelineFiles? pipelines = null, Seq<string> shaderLibraries = default)
        => Located((from shaders in use(static () => NativeCall.Shaders(typeof(MetalMaterials).Assembly))
                    from pins in use(static () => new PinnedMemory())
                    from library in Compiled(device, pipelines ?? new(), shaderLibraries, shaders, pins)
                    select library).Bracket());

    private static IO<MetalMaterials> Compiled(Option<IMTLDevice> device, PipelineFiles pipelines, Seq<string> libraries, UnmanagedMemoryStream shaders, PinnedMemory pins) {
        XxHash128 digest = new XxHash128().Integer(libraries.Count + 1);
        material_shaders embedded = Source(shaders.PositionPointer, checked((int)shaders.Length), MaterialListing.Source);
        return libraries.FoldM((Paths: Seq<string>(), Listing: MaterialListing.Current, Sources: Seq(embedded)), (held, file) =>
            from path in IO.lift(() => Path.GetFullPath(file))
            from code in IO.liftAsync(environment => File.ReadAllBytesAsync(path, environment.Token))
                .MapFail(error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>()
                    ? Fault.Of(MetalReason.Missing, path, inner: error) : error)
            from metadata in IO.liftAsync(environment => File.ReadAllBytesAsync(Path.ChangeExtension(path, ".json"), environment.Token))
                .Catch(static error => error.HasException<FileNotFoundException>(), static _ => IO.pure<byte[]>([]))
            let listing = metadata switch { [] => "{}"u8.ToArray(), _ => metadata }
            select (Paths: held.Paths.Add(path), Listing: held.Listing + MaterialListing.Read(listing),
                Sources: held.Sources.Add(Source(pins.Of<byte>(code), code.Length, listing))))
            .Bind(loaded => (
                from renderer in device.Match(Some: held => use(MetalRenderer.For(held)).Map(Some), None: static () => IO.pure(Option<MetalRenderer>.None))
                let key = (Shaders: digest.GetCurrentHashAsUInt128(), Pipelines: pipelines)
                from native in Apart(_ => renderer.Match(Some: held => held.Opened(key, queue => Compiler(loaded.Sources, queue, held.Textures.NativeRoom)), None: () => Compiler(loaded.Sources, null, default)))
                select new MetalMaterials(native, renderer, key.Shaders, loaded.Paths, loaded.Listing)).BracketFail());

        Fin<NativeResource> Compiler(Seq<material_shaders> sources, IMTL4CommandQueue? queue, (nint Function, nint Context) room) {
            scheduling_opening opening = new() {
                archives = Text(pipelines.Folder), shipped = Text(pipelines.Shipped), script = Text(pipelines.Script),
                memory = new scheduling_memory { room = (delegate* unmanaged[Cdecl]<void*, ulong, ulong>)room.Function, context = (void*)room.Context },
            };
            return Opened(Interface, queue is null ? null : (void*)(nint)queue.Handle, pins.Of<material_shaders>(sources.ToArray()), sources.Count, &opening);

            sbyte* Text(Option<string> path) => (sbyte*)path.Map(stated => (nint)pins.Text(stated)).IfNone(0);
        }

        material_shaders Source(byte* code, int size, ReadOnlyMemory<byte> listing) {
            _ = digest.Bytes(new ReadOnlySpan<byte>(code, size)).Bytes(listing.Span);
            return new material_shaders { bytes = code, size = (nuint)size, listing = (sbyte*)pins.Of(listing), listing_size = (nuint)listing.Length };
        }
    }

    // --- [TEXTURES]

    private Fin<TexturePool> Textures => _renderer.Map(static held => held.Textures).ToFin(Fault.Of(MaterialReason.Unsupported, nameof(Device)));

    internal override int LargestSide => _renderer.Map(static held => held.Textures.LargestSide).IfNone(base.LargestSide);

    internal override Fin<SurfaceTexture> Allocated(PixelExtent extent, int lanes, texture_scalar scalar, bool mapped)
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
           from bytes in lanes.Traverse(count => textures.MappedBytes(Shape(row, count, texture_scalar.float32))).As()
           select long.Min(textures.Available / share / long.Max(1L, bytes.Sum()), (long)textures.Device.MaxBufferLength / bytes.Fold(1L, long.Max));

    private static TextureShape Shape(PixelExtent extent, int lanes, texture_scalar scalar) {
        (MTLPixelFormat one, MTLPixelFormat two, MTLPixelFormat four) = scalar switch {
            texture_scalar.float32 => (MTLPixelFormat.R32Float, MTLPixelFormat.RG32Float, MTLPixelFormat.RGBA32Float),
            texture_scalar.float16 => (MTLPixelFormat.R16Float, MTLPixelFormat.RG16Float, MTLPixelFormat.RGBA16Float),
            texture_scalar.uint32 => (MTLPixelFormat.R32Uint, MTLPixelFormat.RG32Uint, MTLPixelFormat.RGBA32Uint),
            texture_scalar.int32 => (MTLPixelFormat.R32Sint, MTLPixelFormat.RG32Sint, MTLPixelFormat.RGBA32Sint),
            texture_scalar.uint16 => (MTLPixelFormat.R16Uint, MTLPixelFormat.RG16Uint, MTLPixelFormat.RGBA16Uint),
            texture_scalar.int16 => (MTLPixelFormat.R16Sint, MTLPixelFormat.RG16Sint, MTLPixelFormat.RGBA16Sint),
            texture_scalar.uint8 => (MTLPixelFormat.R8Uint, MTLPixelFormat.RG8Uint, MTLPixelFormat.RGBA8Uint),
            texture_scalar.int8 => (MTLPixelFormat.R8Sint, MTLPixelFormat.RG8Sint, MTLPixelFormat.RGBA8Sint),
            texture_scalar.unorm16 => (MTLPixelFormat.R16Unorm, MTLPixelFormat.RG16Unorm, MTLPixelFormat.RGBA16Unorm),
            texture_scalar.unorm8 => (MTLPixelFormat.R8Unorm, MTLPixelFormat.RG8Unorm, MTLPixelFormat.RGBA8Unorm),
        };
        return new(extent, lanes switch { 1 => one, 2 => two, _ => four }, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);
    }

    // --- [DEVICE]

    internal IO<MetalRenderer> Renderer => IO.lift(_renderer.ToFin(Fault.Of(MetalReason.Unsupported, nameof(Device))));

    internal Fin<Unit> Compatible(IMTLDevice device) => Fault.Unless(Device.Exists(held => held.Handle == device.Handle), MetalReason.Invalid, nameof(IMTLDevice));
}
