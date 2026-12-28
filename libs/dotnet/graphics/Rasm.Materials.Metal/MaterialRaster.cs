using System.ComponentModel;
using System.Drawing;
using LanguageExt.UnsafeValueAccess;
using Metal;
using Microsoft.VisualStudio.Threading;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Interchange;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Metal;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed unsafe class MaterialSession : IDisposable {
    internal delegate (material_status Status, nint Made) CreateCall(material_program* program, material_instance* instance, material_error** error);

    internal delegate material_status DesignCall(nint address, material_program* program, material_instance* instance, material_error** error);

    internal delegate material_status SessionCall(nint address, material_error** error);

    internal delegate (material_status Status, T Value) WatchedCall<T>(nint address, uint* cancelled, double* share, material_error** error);

    internal delegate (material_status Status, T Value) SecondCall<T>(
        nint address, material_program* second, material_instance* instance, uint* cancelled, double* share, material_error** error);

    private delegate T InstanceCall<T>(material_program* program, material_instance* instance);

    private readonly AsyncSemaphore _turn = new(1);
    private readonly CancellationTokenSource _dropping = new();
    private readonly CancellationToken _dropped;
    private readonly NativeResource _native;
    private long _asked;

    internal MaterialProgram Program { get; private set; }
    internal MaterialInstance Instance { get; private set; }
    internal MetalMaterials Library => Program.Library;

    private MaterialSession(nint address, Action<nint> destroy, MaterialProgram program, MaterialInstance instance) {
        _dropped = _dropping.Token;
        _native = new NativeResource(address, destroy, program.Native);
        (Program, Instance) = (program, instance);
    }

    internal static Fin<MaterialSession> Of(MaterialProgram program, MaterialDomain domain, CreateCall create, Action<nint> destroy)
        => program.Design.Bound.Bind(design => Instanced(program, design, domain.Instance, (form, instance) =>
            program.Library.Created((_, error) => create(form, instance, error), domain, made => new MaterialSession(made, destroy, program, domain.Instance))));

    private static T Instanced<T>(MaterialProgram program, MaterialDesign.Held design, MaterialInstance owner, InstanceCall<T> call)
        => design.Retained(() => program.Native.Retained(address => {
            using PinnedMemory pins = new();
            return call((material_program*)address, owner.Parameters(design, pins));
        }));

    public void Dispose() {
        _dropping.Cancel();
        _dropping.Dispose();
        _turn.Dispose();
        _native.Dispose();
    }

    // --- [TURNS]

    internal IO<T> InTurn<T>(IO<T> body)
        => (from turn in use(IO.liftAsync(env => _turn.EnterAsync(env.Token)))
            from value in body
            select value).Bracket();

    internal IO<Option<T>> Newest<T>(IO<T> body)
        => from asked in IO.lift(() => Interlocked.Increment(ref _asked))
           from value in InTurn(IO.lift(() => asked == Interlocked.Read(ref _asked)).Bind(newest => newest ? body.Map(Some) : IO.pure(Option<T>.None)))
           select value;

    // --- [CALLS]

    internal T Read<T>(Func<nint, T> read) => _native.Retained(read);

    internal Fin<Unit> Called(SessionCall call, object subject) => _native.Retained(address => Library.Called((_, error) => (call(address, error), unit), subject));

    internal IO<T> Watched<T>(
        WatchedCall<T> call, object subject, Option<IProgress<double>> progress = default, Seq<TextureLease> targets = default, Option<MaterialProgram> second = default)
        => MaterialLibrary.Apart(env => {
            using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _dropped);
            return NativeCall.Watched(either.Token, progress.ValueUnsafe(), (cancelled, share) =>
                _native.Retained(address => Library.Called((_, error) => call(address, cancelled, share, error), subject)));
        }).Catch(static error => error.HasReason(MaterialReason.Stalled), error => IO.lift(() =>
            (Program.Cons(second.ToSeq()).Iter(static held => held.Pictures.Detached()), targets.Iter(static lease => ignore(lease.Detached())))).Bind(_ => IO.fail<T>(error)));

    [Description("Compiles another design for one call beside the one that is formed, which stays")]
    internal IO<T> Beside<T>(MaterialDesign other, SecondCall<T> call, Seq<TextureLease> targets)
        => (from second in use(IO.lift(() => Program).Bind(shown => shown.With(other)))
            from design in IO.lift(other.Bound)
            from value in Watched((address, cancelled, share, error) => Instanced(second, design, Instance, (program, instance) =>
                call(address, program, instance, cancelled, share, error)), nameof(MaterialDesign), None, targets, second)
            select value).Bracket();

    // --- [EDITING]

    [Description("Goes on with another design, or with other things of the surface's own, and says whether that changed anything")]
    internal IO<bool> Edited(MaterialDesign design, Option<MaterialInstance> instance, DesignCall edit, bool always = false)
        => IO.lift(() => (Program, Owner: instance.IfNone(Instance))).Bind(shown =>
            !always && shown.Owner == Instance && shown.Program.Shows(design) ? IO.pure(false) : Taken(shown.Program, design, shown.Owner, edit));

    private IO<bool> Taken(MaterialProgram shown, MaterialDesign design, MaterialInstance owner, DesignCall edit)
        => (from next in use(shown.With(design))
            from taken in IO.lift(() => design.Bound.Bind(held => Instanced(next, held, owner, (program, instance) =>
                Called((address, error) => edit(address, program, instance, error), nameof(MaterialDesign)))))
            from replaced in IO.lift(() => Replaced(next, owner))
            select true).BracketFail();

    private Unit Replaced(MaterialProgram next, MaterialInstance owner) {
        _native.Follow(next.Native);
        next.Dispose();
        return ignore((Program, Instance) = (next, owner));
    }
}

// --- [OUTPUTS]

[Description("Texture a bake fills, with what each of its channels holds")]
public sealed record MaterialPlane(IMTLTexture Texture, params Seq<TextureLane> Lanes) {
    [Description("Every lane of a property, each as it is")]
    public static Seq<TextureLane> Every(material_property property)
        => toSeq(Enumerable.Range(0, property.Channel.Lanes)).Map(lane => new TextureLane(property.Channel, lane)).Strict();

    [Description("Lamp its colors are seen under, with the share of the lamp's own color that eyes take for white. Daylight where none is stated. Light the surface gives off keeps its color")]
    public Option<(LampSpectrum Spectrum, float Adaptation)> Lamp { get; init; }

    internal unsafe material_plane Parameters(PinnedMemory pins) {
        material_plane plane = new() {
            texture = (void*)(nint)Texture.Handle, lane_count = (uint)Lanes.Count,
            light = (Viewing_lamp*)Lamp.Map(lamp => (nint)pins.Of<Viewing_lamp>(new[] { new Viewing_lamp { emitter = lamp.Spectrum.Parameters, adaptation = lamp.Adaptation } })).IfNone(0),
        };
        Span<material_lane> lanes = plane.lanes;
        Lanes.Take(lanes.Length).Map(Coded).ToArray().CopyTo(lanes);
        return plane;
    }

    private static material_lane Coded(TextureLane lane) {
        LevelRange range = lane.Range.IfNone(lane.Inverted ? new LevelRange(0f, 1f) : new LevelRange(0f, 0f));
        return new() {
            property = lane.Channel.Property, lane = (uint)lane.Index,
            least = lane.Inverted ? range.High : range.Low, most = lane.Inverted ? range.Low : range.High,
        };
    }
}

[Description("Part of a domain to write, and the textures that take it. All have one size")]
public sealed record MaterialWindow {
    public Seq<MaterialPlane> Planes { get; init; }

    [Description("Array texture that takes whole rows of the surface record, one slice for each bit of the mask")]
    public Option<(IMTLTexture Texture, ulong Mask)> Rows { get; init; }

    [Description("First texel of the domain the window covers")]
    public Point First { get; init; }

    [Description("Texels of the domain along each side of one that is written")]
    public uint Reduction { get; init; } = 1u;

    internal unsafe material_window Parameters(PinnedMemory pins) => new() {
        planes = pins.Of<material_plane>(Planes.Map(plane => plane.Parameters(pins)).ToArray()),
        plane_count = (nuint)Planes.Count,
        rows = MaterialSurroundings.Pointer(Rows.Map(static rows => rows.Texture)),
        row_mask = Rows.Map(static rows => rows.Mask).IfNone(0ul),
        first = new() { x = (uint)First.X, y = (uint)First.Y },
        reduction = Reduction,
    };
}

// --- [FINDINGS]

[Description("What a bake holds and how long it takes")]
public readonly record struct MaterialCost(
    [property: Description("Bytes held at most, beside the textures that take the result")] long Bytes,
    [property: Description("Bytes needed at the least, in the smallest parts")] long Least,
    [property: Description("Bytes the bake may hold. It forms nothing where it needs more")] long Allowed,
    [property: Description("Time the whole domain takes, known once every stage has run")] Option<NodaTime.Duration> Time,
    [property: Description("Parts formed one after another")] int Parts);

[Description("Least and greatest value of each property that was asked for, over the covered texels of a domain")]
public sealed class MaterialMeasure {
    internal static Seq<material_property> Stored { get; } = material_texel.Stored.Map(static channel => channel.Property).Strict();

    private readonly material_measure _found;

    public Seq<material_property> Properties { get; }

    [Description("The values that are the same everywhere")]
    public MaterialValues Constants { get; }

    [Description("Rows of the surface record that differ somewhere, as a window takes them")]
    public ulong Rows => _found.varying;

    internal MaterialMeasure(material_measure found, Seq<material_property> properties) {
        (_found, Properties) = (found, properties);
        Constants = properties.Bind(static property => property.Sources).Distinct()
            .Fold(MaterialValues.Empty, (held, property) => held.With(property, LaneRange.Of(property, found.least, found.most)));
    }

    [Description("The properties a texture is needed for")]
    public Seq<material_property> Varying => Properties.Filter(property => !Constants.Includes(property)).Strict();

    [Description("Range of a stored property. A derived one has none, as its extremes need not lie at those of its sources")]
    public Option<LaneRange> Range(material_property property) => property.Channel.Derived ? None : Some(LaneRange.Of(property, _found.least, _found.most));
}

[Description("A formed surface on the GPU: one texture for each property that varies, and the values of all others. It outlives the bake it came from")]
public sealed record MaterialPlanes(PixelExtent Extent, MapPlacement Placement, MaterialMeasure Measure, Seq<(material_property Property, TextureLease Texture)> Textures) : IDisposable {
    public Option<TextureLease> Texture(material_property property) => Textures.Find(row => row.Property == property).Map(static row => row.Texture);

    public void Dispose() => ignore(Textures.Iter(static row => row.Texture.Dispose()));
}

// --- [RASTERS]

[Description("One domain of a material, planned once and formed in parts. It goes on where it was stopped, and takes an edited design without forming the stages before the edit again")]
public sealed unsafe class MaterialRaster : IDisposable {
    private sealed class Portion(IProgress<double> whole, double before, double share) : IProgress<double> {
        public void Report(double value) => whole.Report(before + share * value);
    }

    private sealed record Unfinished(Seq<material_property> Asked, uint Reduction, MaterialPlanes Planes);

    private const double MeasureShare = 0.5d;

    private readonly MaterialSession _session;
    private readonly Atom<Option<Unfinished>> _unfinished;

    public PixelExtent Extent { get; }

    public MapPlacement Placement { get; }

    private Rectangle Whole => new(0, 0, Extent.Width, Extent.Height);

    [Description("The design as it is formed now")]
    public MaterialDesign Design => _session.Program.Design;

    [Description("What belongs to the surface alone, as it is formed now")]
    public MaterialInstance Instance => _session.Instance;

    [Description("The regular patterns of that design, and the tiles on which they close")]
    public IO<MaterialSpacings> Spacings => _session.InTurn(IO.lift(() => _session.Program).Bind(static shown => shown.Spacings));

    private MaterialRaster(MaterialSession session, Atom<Option<Unfinished>> unfinished, PixelExtent extent, MapPlacement placement)
        => (_session, _unfinished, Extent, Placement) = (session, unfinished, extent, placement);

    internal static IO<MaterialRaster> Of(MaterialProgram program, MaterialDomain domain, float memory, WorkPace pace)
        => IO.lift(() => {
            material_domain planned = domain.Parameters(program.Domain);
            Atom<Option<Unfinished>> unfinished = Atom(Option<Unfinished>.None);
            return from extent in PixelExtent.Validated((int)planned.width, (int)planned.height)
                   from session in MaterialSession.Of(program, domain, (form, instance, error) => {
                       using PinnedMemory pins = new();
                       material_domain over = planned;
                       material_environment around = domain.Surroundings.Parameters(pins);
                       material_bake* made = null;
                       material_status status = MetalMaterials.Interface->bake_create(form, instance, &over, &around, memory, pace.Parameters, &made, error);
                       GC.KeepAlive(domain);
                       return (status, (nint)made);
                   }, address => {
                       MetalMaterials.Interface->bake_destroy((material_bake*)address);
                       ignore(Abandoned(unfinished));
                   })
                   select new MaterialRaster(session, unfinished, extent, domain.Placement(planned));
        });

    [Description("Stops what is running and lets go of what the bake holds. Finished textures stay with whoever asked for them")]
    public void Dispose() => _session.Dispose();

    private static Unit Abandoned(Atom<Option<Unfinished>> unfinished) {
        Option<Unfinished> left = unfinished.Value;
        ignore(unfinished.Swap(static _ => None));
        return left.Iter(static held => held.Planes.Dispose());
    }

    // --- [COST]

    public MaterialCost Cost
        => _session.Read(static address => {
            material_cost cost = MetalMaterials.Interface->bake_cost_read((material_bake*)address);
            return new MaterialCost(checked((long)cost.bytes), checked((long)cost.least), checked((long)cost.allowed),
                double.IsFinite(cost.seconds) ? Some(NodaTime.Duration.FromSeconds(cost.seconds)) : None, checked((int)cost.parts));
        });

    private static Option<IProgress<double>> Part(Option<IProgress<double>> progress, double before, double share)
        => progress.Map<IProgress<double>>(whole => new Portion(whole, before, share));

    private static Option<IProgress<double>> Part(Option<IProgress<double>> progress, Rectangle window, Rectangle area)
        => Part(progress, (((double)(window.Top - area.Top) * area.Width) + ((double)(window.Left - area.Left) * window.Height)) / ((double)area.Width * area.Height),
            (double)window.Width * window.Height / ((double)area.Width * area.Height));

    // --- [EDITING]

    [Description("Goes on with an edited design, or with strokes or walls of the surface's own, and forms again what lies after the first stage that changed. Pictures both designs show are kept")]
    public IO<Unit> Edit(MaterialDesign design, Option<MaterialInstance> instance = default) => _session.InTurn(Edited(design, instance));

    private IO<Unit> Edited(MaterialDesign design, Option<MaterialInstance> instance)
        => from changed in _session.Edited(design, instance, static (address, program, owner, error) => MetalMaterials.Interface->bake_edit((material_bake*)address, program, owner, error))
           from left in IO.lift(() => changed ? Abandoned(_unfinished) : unit)
           select left;

    [Description("""
        Forms an edited design, all stored properties where none is named, or answers none where a newer edit was asked for while this one waited.
        The one being formed always finishes, so a control that keeps moving keeps showing
        """)]
    public IO<Option<MaterialPlanes>> Follow(MaterialDesign design, Seq<material_property> properties = default, Option<MaterialInstance> instance = default)
        => _session.Newest(Edited(design, instance).Bind(_ => Pictured(Asked(properties), 1u, None)));

    [Description("Where another design changes the surface, in steps of the least visible difference. The one that is formed stays")]
    internal IO<(TextureLease Steps, material_difference Found)> Compared(MaterialDesign other, material_threshold least)
        => _session.InTurn((from left in IO.lift(() => Abandoned(_unfinished))
                            from renderer in _session.Library.Renderer
                            from steps in use(IO.lift(() => renderer.Textures.Leased(new TextureShape(Extent, MTLPixelFormat.R16Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))))
                            from found in _session.Beside(other, (address, second, instance, cancelled, share, error) => {
                                material_threshold visible = least;
                                material_difference difference;
                                material_status status = MetalMaterials.Interface->bake_compare(
                                    (material_bake*)address, second, instance, &visible, (void*)(nint)steps.Texture.Handle, cancelled, share, &difference, error);
                                return (status, difference);
                            }, [steps])
                            select (steps, found)).BracketFail());

    // --- [FORMING]

    private static Seq<material_property> Asked(Seq<material_property> properties) => properties.IsEmpty ? MaterialMeasure.Stored : properties.Distinct().Strict();

    [Description("Finds which properties vary and between which values, so that nobody stores the rest. All stored ones where none is named")]
    public IO<MaterialMeasure> Measure(Seq<material_property> properties = default, Option<IProgress<double>> progress = default) => _session.InTurn(Measured(Asked(properties), progress));

    private IO<MaterialMeasure> Measured(Seq<material_property> asked, Option<IProgress<double>> progress)
        => Measuring(asked, 0u, progress).Map(found => new MaterialMeasure(found.Measure, asked));

    private IO<(material_measure Measure, double Share)> Measuring(Seq<material_property> asked, uint parts, Option<IProgress<double>> progress)
        => _session.Watched((address, cancelled, share, error) => {
            material_measure measure;
            ulong rows = asked.Fold(0ul, static (held, property) => held | property.Rows);
            material_status status = MetalMaterials.Interface->bake_measure((material_bake*)address, rows, parts, cancelled, share, &measure, error);
            return (status, (measure, *share));
        }, nameof(Measure), progress);

    [Description("Fills textures of the caller. A write that was stopped goes on when the same window is asked for again")]
    public IO<Unit> Write(MaterialWindow window, Option<IProgress<double>> progress = default) => _session.InTurn(Written(window, progress));

    private IO<Unit> Written(MaterialWindow window, Option<IProgress<double>> progress, Seq<TextureLease> targets = default) => Writing(window, 0u, progress, targets).Map(static _ => unit);

    private IO<double> Writing(MaterialWindow window, uint parts, Option<IProgress<double>> progress, Seq<TextureLease> targets = default)
        => _session.Watched((address, cancelled, share, error) => (Sent(window, null, parts, cancelled, share, address, error), *share), window, progress, targets);

    [Description("Measures so many parts more. None until every part is measured")]
    public IO<Option<MaterialMeasure>> Advance(uint parts, Seq<material_property> properties = default)
        => IO.lift(() => Asked(properties)).Bind(asked => _session.InTurn(Measuring(asked, uint.Max(1u, parts), None)
            .Map(found => found.Share < 1d ? None : Some(new MaterialMeasure(found.Measure, asked)))));

    [Description("Writes so many parts more, and says which share of the window is done. All of it is once the share is 1")]
    public IO<double> Advance(uint parts, MaterialWindow window) => _session.InTurn(Writing(window, uint.Max(1u, parts), None));

    [Description("Records a window into commands of the caller, who commits them. Every stage must have run before, and the window has to fit the pace")]
    public IO<Unit> Encode(IMTLCommandBuffer commands, MaterialWindow window)
        => _session.InTurn(IO.lift(() => _session.Library.Compatible(commands.Device)
            .Bind(_ => _session.Called((address, error) => Sent(window, commands, 0u, null, null, address, error), window))
            .Map(_ => _session.Program.Pictures.UsedBy(new GpuCommands(commands)))));

    private static material_status Sent(MaterialWindow window, IMTLCommandBuffer? commands, uint parts, uint* cancelled, double* share, nint address, material_error** error) {
        using PinnedMemory pins = new();
        material_window stated = window.Parameters(pins);
        material_status status = MetalMaterials.Interface->bake_write((material_bake*)address, &stated, commands is null ? null : (void*)(nint)commands.Handle, parts, cancelled, share, error);
        GC.KeepAlive(window);
        GC.KeepAlive(commands);
        return status;
    }

    // --- [RESULTS]

    [Description("""
        Forms the properties that vary into textures of their own, of all stored ones where none is named. The reduction gives a smaller picture of the whole domain.
        One that was stopped goes on when the same is asked for again
        """)]
    public IO<MaterialPlanes> Planes(Seq<material_property> properties = default, uint reduction = 1u, Option<IProgress<double>> progress = default)
        => _session.InTurn(Pictured(Asked(properties), reduction, progress));

    private IO<MaterialPlanes> Pictured(Seq<material_property> asked, uint reduction, Option<IProgress<double>> progress)
        => from planes in IO.lift(() => _unfinished.Value.Filter(held => held.Reduction == reduction && held.Asked == asked)).Bind(held => held.Match(
               Some: static left => IO.pure(left.Planes),
               None: () => Begun(asked, reduction, Part(progress, 0d, MeasureShare))))
           from written in planes.Textures.IsEmpty ? unitIO : Written(new MaterialWindow {
               Planes = planes.Textures.Map(static row => new MaterialPlane(row.Texture.Texture, MaterialPlane.Every(row.Property))).Strict(), Reduction = reduction,
           }, Part(progress, MeasureShare, 1d - MeasureShare), planes.Textures.Map(static row => row.Texture)).Catch(static error => !error.Is(Errors.Cancelled), error =>
               IO.lift(() => Abandoned(_unfinished)).Bind(_ => IO.fail<Unit>(error)))
           from finished in IO.lift(() => _unfinished.Swap(static _ => None))
           select planes;

    private IO<MaterialPlanes> Begun(Seq<material_property> asked, uint reduction, Option<IProgress<double>> progress)
        => (from abandoned in IO.lift(() => Abandoned(_unfinished))
            from measure in Measured(asked, progress)
            from extent in IO.lift(PixelExtent.Validated(Extent.Width / (int)reduction, Extent.Height / (int)reduction))
            from renderer in _session.Library.Renderer
            from textures in measure.Varying.MapM(property =>
                use(IO.lift(() => renderer.Textures.Leased(MaterialProgram.Shape(extent, property.Channel.Lanes)))).Map(lease => (property, lease)))
            let planes = new MaterialPlanes(extent, Placement, measure, textures)
            from begun in IO.lift(() => _unfinished.Swap(_ => Some(new Unfinished(asked, reduction, planes))))
            select planes).BracketFail();

    [Description("""
        Forms properties into memory, all stored ones where none is named, over the whole domain or one window of it. Each that is the same everywhere becomes a value.
        After an edit that reached one brick, form its window and lay it on the maps of the wall. A window is formed without the rest being measured
        """)]
    public IO<MaterialMaps> Maps(Seq<material_property> properties = default, Option<Rectangle> window = default, Option<IProgress<double>> progress = default)
        => _session.InTurn(window.Match(
            Some: area => Laid(area, MaterialValues.Empty, Asked(properties), static _ => None, progress),
            None: () => Measured(Asked(properties), Part(progress, 0d, MeasureShare)).Bind(measure =>
                Laid(Whole, measure.Constants, measure.Varying, measure.Range, Part(progress, MeasureShare, 1d - MeasureShare)))));

    private IO<MaterialMaps> Laid(Rectangle area, MaterialValues constants, Seq<material_property> varying, Func<material_property, Option<LaneRange>> covered, Option<IProgress<double>> progress)
        => from renderer in _session.Library.Renderer
           from windows in IO.lift(Windows(area, varying, renderer.Textures))
           from blank in IO.lift(MaterialMaps.Of(Extent, area, Placement, constants, varying))
           from maps in windows.AsEnumerable().FoldM(blank, (held, window) =>
               (from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
                from targets in varying.MapM(property => use(IO.lift(() => renderer.Textures.Mapped(MaterialProgram.Shape(size, property.Channel.Lanes)))).Map(lease => (Property: property, Lease: lease)))
                from written in Written(new MaterialWindow {
                    Planes = targets.Map(static target => new MaterialPlane(target.Lease.Texture, MaterialPlane.Every(target.Property))).Strict(), First = window.Location,
                }, Part(progress, window, area), targets.Map(static target => target.Lease))
                from planes in IO.lift(() => targets.Traverse(target =>
                    PropertyPlane.Of(target.Property, Extent, window, () => target.Lease.Texels<float>(), covered(target.Property))).As())
                from part in IO.lift(MaterialMaps.Of(constants, planes))
                from laid in IO.lift(() => held.With(part))
                select laid).Bracket())
           select maps;

    [Description("""
        Writes properties to one EXR, all of them where none is named, and holds as much of the surface at a time as the GPU has room for.
        A placement replaces that of the domain, for a tile laid at another width. An uncompressed file is read where it is looked at, so a wall of any size can be opened again
        """)]
    public IO<Unit> Archive(
        Stream stream, Seq<material_property> properties = default, MaterialExr? format = null, Option<MapPlacement> placement = default, Option<IProgress<double>> progress = default)
        => _session.InTurn(from measure in Measured(properties.IsEmpty
                               ? MaterialMeasure.Stored + toSeq(MaterialListing.Current.Channels).Filter(static channel => channel.Derived).Map(static channel => channel.Property) : Asked(properties),
                               Part(progress, 0d, MeasureShare))
                           let stored = measure.Varying.IsEmpty ? measure.Properties.Take(1).Strict() : measure.Varying
                           from renderer in _session.Library.Renderer
                           from height in IO.lift(Windows(Whole, stored, renderer.Textures).Map(static windows => windows[0].Height))
                           let formed = Followed(measure, stored, height, Part(progress, MeasureShare, 1d - MeasureShare))
                           from saved in (format ?? new()).Write(stream, placement.IfNone(Placement), measure.Constants, stored.Map(property => (property,
                               new PixelStream(Extent, Whole, new PixelContent.Values(), region => formed(region).Bind(maps => maps.Stream(property).Read(region))), measure.Range(property))).Strict())
                           select saved);

    [Description("Maps that hold a region asked for from the top down. A window is formed as tall as the room allows and kept until a region reaches past it")]
    private Func<Rectangle, IO<MaterialMaps>> Followed(MaterialMeasure measure, Seq<material_property> stored, int height, Option<IProgress<double>> progress) {
        Atom<Option<MaterialMaps>> formed = Atom(Option<MaterialMaps>.None);
        return region => IO.lift(() => formed.Value.Filter(held => held.Window.Contains(region))).Bind(found => found.Match(Some: IO.pure, None: () =>
            from dropped in IO.lift(() => formed.Swap(static _ => None))
            let area = region with { Height = int.Min(int.Max(height, region.Height), Extent.Height - region.Y) }
            from maps in Laid(area, measure.Constants, stored, measure.Range, Part(progress, area, Whole))
            from held in IO.lift(() => formed.Swap(_ => Some(maps)))
            select maps));
    }

    [Description("Windows that cover an area, each as large as a texture may be. Beside a window lie its copy and what the bake holds, so it takes a quarter of the free memory")]
    private static Fin<Seq<Rectangle>> Windows(Rectangle area, Seq<material_property> varying, TexturePool textures) {
        int across = int.Min(area.Width, textures.LargestSide);
        return from row in PixelExtent.Validated(across, 1)
               from bytes in varying.Traverse(property => textures.MappedBytes(MaterialProgram.Shape(row, property.Channel.Lanes))).As()
               let held = long.Min(textures.Available / 4 / long.Max(1L, bytes.Sum(static plane => plane)), (long)textures.Device.MaxBufferLength / bytes.Fold(1L, long.Max))
               let down = (int)long.Clamp(held, 1L, int.Min(area.Height, textures.LargestSide))
               select varying.IsEmpty ? [] : toSeq(from y in Enumerable.Sequence(area.Top, area.Bottom - 1, down)
                                                   from x in Enumerable.Sequence(area.Left, area.Right - 1, across)
                                                   select Rectangle.Intersect(area, new Rectangle(x, y, across, down))).Strict();
    }
}
