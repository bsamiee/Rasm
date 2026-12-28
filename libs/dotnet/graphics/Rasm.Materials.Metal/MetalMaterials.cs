using System.ComponentModel;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Metal;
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
    public UInt128 ShaderDigest { get; }
    public Seq<string> ShaderLibraries { get; }

    [Description("Draws this library's materials, for everyone who shares it")]
    public SceneRenderer Scenes { get; }

    private MetalMaterials(NativeResource native, Option<MetalRenderer> renderer, UInt128 shaderDigest, Seq<string> shaderLibraries, MaterialListing listing)
        : base(Interface, new NativeResource(native.DangerousGetHandle(), static _ => { }, native), listing) {
        ignore(renderer.IsNone ? fun(native.Dispose)() : unit);
        (_renderer, Device) = (renderer, renderer.Map(static held => held.Device));
        (ShaderDigest, ShaderLibraries, Scenes) = (shaderDigest, shaderLibraries, new SceneRenderer(this));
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

    public static IO<MetalMaterials> Open(Option<IMTLDevice> device, Option<string> archives = default, Seq<string> shaderLibraries = default)
        => Located((from shaders in use(static () => NativeCall.Shaders(typeof(MetalMaterials).Assembly))
                    from pins in use(static () => new PinnedMemory())
                    from library in Compiled(device, archives, shaderLibraries, shaders, pins)
                    select library).Bracket());

    private static IO<MetalMaterials> Compiled(Option<IMTLDevice> device, Option<string> archives, Seq<string> libraries, UnmanagedMemoryStream shaders, PinnedMemory pins) {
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
                let key = (Shaders: digest.GetCurrentHashAsUInt128(), Archives: archives)
                from native in Apart(_ => renderer.Match(Some: held => held.Opened(key, queue => Compiler(loaded.Sources, queue, held.Textures.NativeRoom)), None: () => Compiler(loaded.Sources, null, default)))
                select new MetalMaterials(native, renderer, key.Shaders, loaded.Paths, loaded.Listing)).BracketFail());

        Fin<NativeResource> Compiler(Seq<material_shaders> sources, IMTL4CommandQueue? queue, (nint Function, nint Context) room) {
            scheduling_opening opening = new() {
                archives = (sbyte*)archives.Map(path => (nint)pins.Text(path)).IfNone(0),
                memory = new scheduling_memory { room = (delegate* unmanaged[Cdecl]<void*, ulong, ulong>)room.Function, context = (void*)room.Context },
            };
            return Opened(Interface, queue is null ? null : (void*)(nint)queue.Handle, pins.Of<material_shaders>(sources.ToArray()), sources.Count, &opening);
        }

        material_shaders Source(byte* code, int size, ReadOnlyMemory<byte> listing) {
            _ = digest.Bytes(new ReadOnlySpan<byte>(code, size)).Bytes(listing.Span);
            return new material_shaders { bytes = code, size = (nuint)size, listing = (sbyte*)pins.Of(listing), listing_size = (nuint)listing.Length };
        }
    }

    // --- [FORMING]

    internal IO<MetalRenderer> Renderer => IO.lift(_renderer.ToFin(Fault.Of(MetalReason.Unsupported, nameof(Device))));

    internal Fin<Unit> Compatible(IMTLDevice device) => Fault.Unless(Device.Exists(held => held.Handle == device.Handle), MetalReason.Invalid, nameof(IMTLDevice));

    [Description("Compiles a design of any library to be formed on any number of domains. Pictures it names are read from their files unless a reader is given")]
    public IO<MaterialProgram> Compile(MaterialDesign design, Func<MaterialImage, IO<PixelFrame>>? opened = null) => MaterialProgram.Compiled(this, design, opened ?? (static image => image.Open()));
}
