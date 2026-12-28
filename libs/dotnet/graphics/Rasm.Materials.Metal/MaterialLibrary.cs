using System.Collections.Generic;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using System.Text;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MaterialLibrary : MetalHandle {
    internal delegate (material_status Status, T Value) NativeCall<T>(material_library* library, material_error** error);

    private static readonly Lazy<nint> s_interface = new(static () => {
        material_interface* table = NativeMethods.material_interface_resolve(NativeMethods.InterfaceDigest);
        return table is null ? throw new InvalidOperationException($"{nameof(material_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}") : (nint)table;
    });

    internal static material_interface* Table => (material_interface*)s_interface.Value;

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static ()
        => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))).Bind(static device => Open(device).RunSafe()));

    public IMTLDevice Device { get; }
    public UInt128 ShaderDigest { get; }
    public Seq<string> ShaderLibraries { get; }

    public Seq<MaterialStage> Stages { get; }
    public FrozenDictionary<string, MaterialStage> Parts { get; }
    private readonly FrozenDictionary<string, MaterialStage> _stages;

    private MaterialLibrary(material_library* library, IMTLDevice device, UInt128 shaderDigest, Seq<string> shaderLibraries, Seq<MaterialListing> listings) : base((nint)library) {
        Device = device;
        ShaderDigest = shaderDigest;
        ShaderLibraries = shaderLibraries;
        Stages = toSeq(listings.Bind(static listing => toSeq(listing.Stages)).DistinctBy(static stage => stage.Name, StringComparer.Ordinal)).Strict();
        _stages = Stages.ToFrozenDictionary(static stage => stage.Name, StringComparer.Ordinal);
        Parts = (listings.Bind(static listing => toSeq(listing.Parts)) + Stages).DistinctBy(static stage => stage.Name, StringComparer.Ordinal)
            .ToFrozenDictionary(static stage => stage.Name, StringComparer.Ordinal);
    }

    protected override void Destroy(nint value) => Table->library_destroy((material_library*)value);

    // --- [OPENING]

    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

    public static IO<MaterialLibrary> Open(IMTLDevice device, Option<string> archives = default, Seq<string> shaderLibraries = default)
        => (from shaders in use(Embedded<MaterialLibrary>)
            from pins in use(static () => new PinnedMemory())
            from library in Opened(device, archives, shaderLibraries, shaders, pins)
            select library).Bracket()
            .MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
                ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error);

    private static IO<MaterialLibrary> Opened(IMTLDevice device, Option<string> archives, Seq<string> libraries, UnmanagedMemoryStream shaders, PinnedMemory pins) {
        XxHash128 digest = new XxHash128().Integer(libraries.Count + 1);
        material_shaders embedded = Source(shaders.PositionPointer, checked((int)shaders.Length), MaterialListing.Source);
        return libraries.FoldM((Paths: Seq<string>(), Listings: Seq(MaterialListing.Current), Sources: Seq(embedded)), (held, file) =>
            from path in IO.lift(() => Path.GetFullPath(file))
            from code in IO.liftAsync(environment => File.ReadAllBytesAsync(path, environment.Token))
                .MapFail(error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>()
                    ? Fault.Of(MetalReason.Missing, path, inner: error) : error)
            from metadata in IO.liftAsync(environment => File.ReadAllBytesAsync(Path.ChangeExtension(path, ".json"), environment.Token))
                .Catch(static error => error.HasException<FileNotFoundException>(), static _ => IO.pure<byte[]>([]))
            let listing = metadata switch { [] => "{}"u8.ToArray(), _ => metadata }
            select (Paths: held.Paths.Add(path), Listings: held.Listings.Add(MaterialListing.Read(listing)),
                Sources: held.Sources.Add(Source(pins.Of<byte>(code), code.Length, listing))))
            .Bind(loaded => IO.lift(() => {
                material_shaders* first = pins.Of<material_shaders>(loaded.Sources.ToArray());
                sbyte* folder = (sbyte*)archives.Map(path => (nint)pins.Text(path)).IfNone(0);
                return Answered((_, error) => {
                    material_library* made = null;
                    material_status status = Table->library_open(
                        NativeMethods.InterfaceDigest, (void*)(nint)device.Handle, first, (nuint)loaded.Sources.Count, folder, &made, error);
                    return (status, (nint)made);
                }, library: null, device.Name).Map(made => new MaterialLibrary((material_library*)made, device, digest.GetCurrentHashAsUInt128(), loaded.Paths, loaded.Listings));
            }));

        material_shaders Source(byte* code, int size, ReadOnlyMemory<byte> listing) {
            _ = digest.Bytes(new ReadOnlySpan<byte>(code, size)).Bytes(listing.Span);
            return new material_shaders { bytes = code, size = (nuint)size, listing = (sbyte*)pins.Of(listing), listing_size = (nuint)listing.Length };
        }
    }

    // --- [CALLS]

    internal Fin<Unit> Compatible(params Seq<IMTLDevice> devices)
        => Fault.Unless(devices.ForAll(device => device.Handle == Device.Handle), MetalReason.Invalid, nameof(IMTLDevice));

    internal Fin<T> Called<T>(NativeCall<T> call, object subject) => Retained(() => Answered(call, (material_library*)handle, subject));

    internal Fin<T> Created<T>(NativeCall<nint> call, object subject, Func<nint, T> create)
        => Retained(() => Answered(call, (material_library*)handle, subject).Map(create));

    private static Fin<T> Answered<T>(NativeCall<T> call, material_library* library, object subject) {
        material_interface* table = Table;
        material_error* error = null;
        try {
            (material_status status, T value) = call(library, &error);
            string place = Text(table->error_place_read(error));
            object told = place.Length > 0 ? place : subject;
            return status switch {
                material_status.done => value,
                material_status.missing => Fault.Of(MetalReason.Missing, told, inner: Cause(error)),
                material_status.invalid => Fault.Of(MetalReason.Invalid, told, inner: Cause(error)),
                material_status.unsupported => Fault.Of(MetalReason.Unsupported, told, inner: Cause(error)),
                material_status.failed => Fault.Of(MetalReason.Failed, told, inner: Cause(error)),
                material_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, told, inner: Cause(error)),
                material_status.stalled => Fault.Of(MetalReason.Stalled, told, inner: Cause(error)),
            };
        } finally {
            table->error_destroy(error);
        }
    }

    private static Option<Error> Cause(material_error* error) => error is null ? None : Some(Error.New(Text(Table->error_message_read(error))));

    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    internal static UnitsNet.Length DefaultWidth { get; } = UnitsNet.Length.FromMeters(1d);

    public Option<MaterialStage> Stage(string name) => Optional(_stages.GetValueOrDefault(name));

    internal MaterialStage Stage(material_node node) => _stages[Text(node.stage)];

    internal UnitsNet.Length Width(material_graph* graph)
        => Width(toSeq(Range(0, (int)graph->count)).Map(index => Stage(graph->nodes[index])));

    internal static UnitsNet.Length Width(Seq<MaterialStage> stages)
        => (stages.Filter(static stage => stage.Role is material_role.substance).Last || stages.Last)
            .Filter(static stage => stage.Width > 0f).Map(static stage => UnitsNet.Length.FromMeters(stage.Width)).IfNone(DefaultWidth);

    // --- [MATERIALS]

    public static material_sheet QuickSheet => Table->sheet_quick_read();

    public Fin<MaterialDesign> Design(string text, Option<string> origin = default) => MaterialDesign.Of(this, text, origin);

    public IO<Unit> Archive(MaterialSource material, Stream stream, int texels, UnitsNet.Length span, Option<UnitsNet.Length> width = default,
        Option<MaterialAtlas> atlas = default, Func<MaterialBaking, MaterialBaking>? adjusted = null, Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => Baking(material, texels, width, atlas, adjusted, opened, (_, program, extent, baking) =>
            program.Archive(stream, extent, span, baking, (material_texel.Stored + toSeq(MaterialListing.Current.Channels).Filter(static channel => channel.Derived))
                .Map(static channel => channel.Property)));

    public IO<MaterialMaps> Baked(MaterialSource material, TextureProfile profile, int texels, Option<UnitsNet.Length> width = default,
        Option<MaterialAtlas> atlas = default, Func<MaterialBaking, MaterialBaking>? adjusted = null, Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => Baking(material, texels, width, atlas, adjusted, opened, (_, program, extent, baking) => program.Read(extent, baking, profile));

    public IO<MaterialMaps> Baked(
        MaterialSource material, Option<UnitsNet.Length> width = default, int texels = 2048, Seq<material_property> channels = default,
        Option<MaterialAtlas> atlas = default, Func<MaterialBaking, MaterialBaking>? adjusted = null, Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => Baking(material, texels, width, atlas, adjusted, opened, (renderer, program, extent, baking) =>
            program.Read(renderer, extent, baking, channels.IsEmpty ? material_texel.Stored.Map(static channel => channel.Property) : channels));

    private IO<T> Baking<T>(MaterialSource material, int texels, Option<UnitsNet.Length> width, Option<MaterialAtlas> atlas,
        Func<MaterialBaking, MaterialBaking>? adjusted, Func<MaterialImage, IO<PixelFrame>>? opened,
        Func<MetalRenderer, MaterialProgram, PixelExtent, MaterialBaking, IO<T>> render)
        => WithProgram(material, opened, (renderer, program) => IO.lift(atlas.Match(
                Some: static held => PixelExtent.Validated((int)held.Positions.Width, (int)held.Positions.Height), None: () => PixelExtent.Validated(texels, texels)))
            .Bind(extent => render(renderer, program, extent, (adjusted ?? identity)(program.Baking(extent, width, atlas)))));

    private IO<T> WithProgram<T>(MaterialSource material, Func<MaterialImage, IO<PixelFrame>>? opened, Func<MetalRenderer, MaterialProgram, IO<T>> render)
        => (from renderer in MetalRenderer.For(Device)
            from program in use(MaterialProgram.Compiled(this, renderer.Textures, material, opened))
            from result in render(renderer, program)
            select result).Bracket();

    public IO<PixelFrame> Pictured(MaterialSource material, int pixels, Option<material_sheet> sheet = default, Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => Pictured<PixelFrame>(material, pixels, static target => MaterialProgram.Read(target.Texture, target.Shape.Extent, 4,
            new PixelContent.Colors(AlphaConvention.Associated, ColorMetadata.LinearSrgb.Encoding)), sheet, opened);

    public IO<T> Pictured<T>(MaterialSource material, int pixels, Func<TextureLease, Fin<T>> display, Option<material_sheet> sheet = default,
        Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => WithProgram(material, opened, (renderer, program) =>
            from extent in IO.lift(PixelExtent.Validated(pixels * int.PopCount((int)sheet.Map(static held => held.views).IfNone(material_view_flags.whole)), pixels))
            from target in use(IO.lift(() => renderer.Textures.Mapped(MaterialProgram.Shape(extent, 4))))
            from drawn in program.Pictured(target, sheet)
            from picture in IO.lift(() => display(target))
            select picture);

    // --- [USAGE]

    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called(static (library, _) => {
            material_usage usage = Table->library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}

public abstract class MaterialHandle : MetalHandle {
    internal MaterialLibrary Library { get; }

    private protected MaterialHandle(MaterialLibrary library, nint native) : base(native, library) => Library = library;
}
