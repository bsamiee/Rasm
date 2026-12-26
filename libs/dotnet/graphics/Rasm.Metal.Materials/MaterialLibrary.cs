using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MaterialLibrary : MetalHandle {
    internal delegate (material_status Status, T Value) NativeCall<T>(material_library* library, material_error** error);

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static ()
        => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))).Bind(static device => Open(device).RunSafe()));

    public IMTLDevice Device { get; }

    public Seq<MaterialStage> Stages { get; }
    public FrozenDictionary<string, MaterialStage> Parts { get; }
    private readonly FrozenDictionary<string, MaterialStage> _stages;

    private MaterialLibrary(material_library* library, IMTLDevice device, Seq<MaterialListing> listings) : base((nint)library) {
        Device = device;
        Stages = toSeq(listings.Bind(static listing => toSeq(listing.Stages)).DistinctBy(static stage => stage.Name, StringComparer.Ordinal)).Strict();
        _stages = Stages.ToFrozenDictionary(static stage => stage.Name, StringComparer.Ordinal);
        Parts = (listings.Bind(static listing => toSeq(listing.Parts)) + Stages).DistinctBy(static stage => stage.Name, StringComparer.Ordinal)
            .ToFrozenDictionary(static stage => stage.Name, StringComparer.Ordinal);
    }

    protected override void Destroy(nint value) => NativeMethods.material_library_destroy((material_library*)value);

    // --- [OPENING]

    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

    public static IO<MaterialLibrary> Open(IMTLDevice device, Option<string> archives = default, Seq<string> shaderLibraries = default)
        => shaderLibraries.MapM(Loaded).Bind(sources => IO.lift(() => Opened(device, archives, sources)))
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error);

    private static IO<(string Path, ReadOnlyMemory<byte> Bytes)> Loaded(string path)
        => IO.liftAsync(environment => File.ReadAllBytesAsync(Path.ChangeExtension(path, ".json"), environment.Token))
            .Catch(static error => error.HasException<FileNotFoundException>(), static _ => IO.pure<byte[]>([]))
            .Map(bytes => (path, (ReadOnlyMemory<byte>)(bytes switch { [] => "{}"u8.ToArray(), _ => bytes })));

    private static Fin<MaterialLibrary> Opened(IMTLDevice device, Option<string> archives, Seq<(string Path, ReadOnlyMemory<byte> Bytes)> libraries) {
        Seq<MaterialListing> listings = MaterialListing.Current.Cons(libraries.Map(static source => MaterialListing.Read(source.Bytes.Span))).Strict();
        using UnmanagedMemoryStream shaders = Embedded<MaterialLibrary>();
        using PinnedMemory pins = new();
        material_shaders[] sources = [
            new() {
                bytes = shaders.PositionPointer, size = (nuint)shaders.Length,
                listing = (sbyte*)pins.Of(MaterialListing.Source), listing_size = (nuint)MaterialListing.Source.Length,
            },
            .. libraries.Map(source => new material_shaders { path = pins.Text(source.Path), listing = (sbyte*)pins.Of(source.Bytes), listing_size = (nuint)source.Bytes.Length }),
        ];
        material_shaders* first = pins.Of<material_shaders>(sources);
        sbyte* folder = (sbyte*)archives.Map(path => (nint)pins.Text(path)).IfNone(0);
        return Answered((_, error) => {
            material_library* made = null;
            material_status status = NativeMethods.material_library_open(
                NativeMethods.InterfaceDigest, (void*)(nint)device.Handle, first, (nuint)sources.Length, folder, &made, error);
            return (status, (nint)made);
        }, library: null, device.Name).Map(made => new MaterialLibrary((material_library*)made, device, listings));
    }

    // --- [CALLS]

    internal Fin<T> Called<T>(NativeCall<T> call, object subject) => Retained(() => Answered(call, (material_library*)handle, subject));

    internal Fin<T> Created<T>(NativeCall<nint> call, object subject, Func<nint, T> create)
        => Retained(() => Answered(call, (material_library*)handle, subject).Map(create));

    private static Fin<T> Answered<T>(NativeCall<T> call, material_library* library, object subject) {
        material_error* error = null;
        try {
            (material_status status, T value) = call(library, &error);
            string place = Text(NativeMethods.material_error_place_read(error));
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
            NativeMethods.material_error_destroy(error);
        }
    }

    private static Option<Error> Cause(material_error* error) => error is null ? None : Some(Error.New(Text(NativeMethods.material_error_message_read(error))));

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

    public static material_sheet QuickSheet => NativeMethods.material_sheet_quick_read();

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
        => Baking(material, texels, width, atlas, adjusted, opened, (encoder, program, extent, baking) =>
            program.Read(encoder, extent, baking, channels.IsEmpty ? material_texel.Stored.Map(static channel => channel.Property) : channels));

    private IO<T> Baking<T>(MaterialSource material, int texels, Option<UnitsNet.Length> width, Option<MaterialAtlas> atlas,
        Func<MaterialBaking, MaterialBaking>? adjusted, Func<MaterialImage, IO<PixelFrame>>? opened,
        Func<PassEncoder, MaterialProgram, PixelExtent, MaterialBaking, IO<T>> render)
        => WithProgram(material, opened, (encoder, program) => IO.lift(atlas.Match(
                Some: static held => PixelExtent.Validated((int)held.Positions.Width, (int)held.Positions.Height), None: () => PixelExtent.Validated(texels, texels)))
            .Bind(extent => render(encoder, program, extent, (adjusted ?? identity)(program.Baking(extent, width, atlas)))));

    private IO<T> WithProgram<T>(MaterialSource material, Func<MaterialImage, IO<PixelFrame>>? opened, Func<PassEncoder, MaterialProgram, IO<T>> render)
        => (from encoder in PassEncoder.For(Device)
            from program in use(MaterialProgram.Compiled(this, encoder.Textures, material, opened))
            from result in render(encoder, program)
            select result).Bracket();

    public IO<PixelFrame> Pictured(MaterialSource material, int pixels, Option<material_sheet> sheet = default, Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => Pictured<PixelFrame>(material, pixels, static target => MaterialProgram.Read(target.Texture, target.Shape.Extent, 4,
            new PixelContent.Colors(AlphaConvention.Associated, ColorMetadata.LinearSrgb.Encoding)), sheet, opened);

    public IO<T> Pictured<T>(MaterialSource material, int pixels, Func<TextureLease, Fin<T>> display, Option<material_sheet> sheet = default,
        Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => WithProgram(material, opened, (encoder, program) =>
            from extent in IO.lift(PixelExtent.Validated(pixels * int.PopCount((int)sheet.Map(static held => held.views).IfNone(material_view_flags.whole)), pixels))
            from target in use(IO.lift(() => encoder.Textures.Mapped(MaterialProgram.Shape(extent, 4))))
            from drawn in program.Pictured(target, sheet)
            from picture in IO.lift(() => display(target))
            select picture);

    // --- [USAGE]

    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called(static (library, _) => {
            material_usage usage = NativeMethods.material_library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}

public abstract class MaterialHandle : MetalHandle {
    internal MaterialLibrary Library { get; }

    private protected MaterialHandle(MaterialLibrary library, nint native) : base(native, library) => Library = library;
}
