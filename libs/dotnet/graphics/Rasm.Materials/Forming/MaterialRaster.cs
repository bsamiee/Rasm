using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Interchange;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Traversals;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTPUTS]

public sealed record MaterialPlane(SurfaceTexture Texture, params Seq<TextureLane> Lanes) {
    public MaterialPlane(SurfaceTexture texture, MaterialProperty property) : this(texture, Every(property)) { }

    public static Seq<TextureLane> Every(MaterialProperty property)
        => toSeq(Enumerable.Range(0, property.Lanes)).Map(lane => new TextureLane(property, lane)).Strict();

    public Option<(LampEmitter Emitter, float Adaptation)> Lamp { get; init; }

    internal unsafe material_plane Parameters(MaterialLibrary library, PinnedMemory pins) {
        material_plane plane = new() {
            texture = library.Address(Texture, pins), lane_count = (uint)Lanes.Count,
            light = (shading_viewing_lamp*)Lamp.Map(lamp => (nint)pins.Of<shading_viewing_lamp>(new[] { new shading_viewing_lamp { emitter = lamp.Emitter.Parameters, adaptation = lamp.Adaptation } })).IfNone(0),
        };
        Code(Lanes, plane.lanes);
        return plane;
    }

    internal static void Code(Seq<TextureLane> lanes, Span<material_lane> channels) {
        lanes.Take(channels.Length).Map(Coded).ToArray().CopyTo(channels);

        static material_lane Coded(TextureLane lane) {
            LevelRange range = lane.Range.IfNone(lane.Inverted ? new LevelRange(0f, 1f) : new LevelRange(0f, 0f));
            return new() {
                property = lane.Property, lane = (uint)lane.Index,
                least = lane.Inverted ? range.High : range.Low, most = lane.Inverted ? range.Low : range.High,
            };
        }
    }
}

public sealed record MaterialWindow {
    public Seq<MaterialPlane> Planes { get; init; }

    public Option<(SurfaceTexture Texture, ulong Mask)> Rows { get; init; }

    public Point First { get; init; }

    public uint Reduction { get; init; } = 1u;

    internal Seq<SurfaceTexture> Textures => Planes.Map(static plane => plane.Texture) + Rows.Map(static rows => rows.Texture).ToSeq();

    internal unsafe material_window Parameters(MaterialLibrary library, PinnedMemory pins) => new() {
        planes = pins.Of<material_plane>(Planes.Map(plane => plane.Parameters(library, pins)).ToArray()),
        plane_count = (nuint)Planes.Count,
        rows = library.Address(Rows.Map(static rows => rows.Texture), pins),
        row_mask = Rows.Map(static rows => rows.Mask).IfNone(0ul),
        first = new() { x = (uint)First.X, y = (uint)First.Y },
        reduction = Reduction,
    };
}

// --- [FINDINGS]

public readonly record struct MaterialCost(
    long Bytes,
    long Least,
    long Allowed,
    Option<NodaTime.Duration> Time,
    int Parts);

public sealed class MaterialMeasure {
    private readonly material_measure _found;

    public Seq<MaterialProperty> Properties { get; }

    public MaterialValues Constants { get; }

    public ulong Rows => _found.varying;

    internal MaterialMeasure(material_measure found, Seq<MaterialProperty> properties) {
        (_found, Properties) = (found, properties);
        Constants = properties.Bind(static property => property.Sources).Distinct()
            .Fold(MaterialValues.Empty, (held, property) => held.With(property, LaneRange.Of(property, found.least, found.most)));
    }

    public Seq<MaterialProperty> Varying => Properties.Filter(property => !Constants.Includes(property)).Strict();

    public Option<LaneRange> Range(MaterialProperty property) => property.Channel.Derived ? None : Some(LaneRange.Of(property, _found.least, _found.most));
}

public sealed record MaterialPlanes(PixelExtent Extent, MapPlacement Placement, MaterialMeasure Measure, Seq<(MaterialProperty Property, SurfaceTexture Texture)> Textures) : IDisposable {
    public Option<SurfaceTexture> Texture(MaterialProperty property) => Textures.Find(row => row.Property == property).Map(static row => row.Texture);

    public void Dispose() => ignore(Textures.Iter(static row => row.Texture.Dispose()));
}

// --- [RASTERS]

public sealed unsafe class MaterialRaster : IDisposable {
    private sealed class Portion(IProgress<double> whole, double before, double share) : IProgress<double> {
        public void Report(double value) => whole.Report(before + share * value);
    }

    private sealed record Unfinished(Seq<MaterialProperty> Asked, uint Reduction, MaterialPlanes Planes);

    private const double MeasureShare = 0.5d;

    private readonly MaterialSession _session;
    private readonly Ref<Option<Unfinished>> _unfinished;

    public PixelExtent Extent { get; }

    public MapPlacement Placement { get; }

    internal MaterialLibrary Library => _session.Library;

    private Rectangle Whole => new(0, 0, Extent.Width, Extent.Height);

    public MaterialDesign Design => _session.Program.Design;

    public MaterialInstance Instance => _session.Instance;

    public IO<MaterialSpacings> Spacings => _session.InTurn(IO.lift(() => _session.Program).Bind(static shown => shown.Spacings));

    private MaterialRaster(MaterialSession session, Ref<Option<Unfinished>> unfinished, PixelExtent extent, MapPlacement placement)
        => (_session, _unfinished, Extent, Placement) = (session, unfinished, extent, placement);

    internal static IO<MaterialRaster> Of(MaterialProgram program, MaterialDomain domain, float memory, WorkPace pace)
        => IO.lift(() => {
            Ref<Option<Unfinished>> unfinished = Ref(Option<Unfinished>.None);
            material_interface* table = program.Library.Table;
            return from planned in MaterialSession.Of(program, domain, (form, instance, over, around, error) => {
                material_bake* made = null;
                return (table->bake_create(form, instance, over, around, memory, pace.Parameters, &made, error), (nint)made);
            }, address => {
                table->bake_destroy((material_bake*)address);
                ignore(Abandoned(unfinished));
            })
                   from extent in PixelExtent.Validated((int)planned.Domain.width, (int)planned.Domain.height)
                   select new MaterialRaster(planned.Session, unfinished, extent, domain.Placement(planned.Domain));
        });

    public void Dispose() => _session.Dispose();

    private static Unit Abandoned(Ref<Option<Unfinished>> unfinished)
        => atomic(() => (Held: unfinished.Value, Next: unfinished.Swap(static _ => None)).Held).Iter(static held => held.Planes.Dispose());

    // --- [COST]

    public MaterialCost Cost
        => _session.Read(address => {
            material_cost cost = Library.Table->bake_cost_read((material_bake*)address);
            return new MaterialCost(checked((long)cost.bytes), checked((long)cost.least), checked((long)cost.allowed),
                double.IsFinite(cost.seconds) ? Some(NodaTime.Duration.FromSeconds(cost.seconds)) : None, checked((int)cost.parts));
        });

    private static Option<IProgress<double>> Part(Option<IProgress<double>> progress, double before, double share)
        => progress.Map<IProgress<double>>(whole => new Portion(whole, before, share));

    private static Option<IProgress<double>> Part(Option<IProgress<double>> progress, Rectangle window, Rectangle area)
        => Part(progress, ((double)(window.Top - area.Top) * area.Width + (double)(window.Left - area.Left) * window.Height) / ((double)area.Width * area.Height),
            (double)window.Width * window.Height / ((double)area.Width * area.Height));

    // --- [EDITING]

    public IO<Unit> Edit(MaterialDesign design, Option<MaterialSurroundings> surroundings = default, Option<MaterialInstance> instance = default)
        => _session.InTurn(Edited(design, surroundings, instance));

    private IO<Unit> Edited(MaterialDesign design, Option<MaterialSurroundings> surroundings, Option<MaterialInstance> instance)
        => _session.Edited(design, instance, (address, program, owner, error) => {
            using PinnedMemory pins = new();
            material_environment* around = (material_environment*)surroundings.Map(stated => (nint)pins.Of<material_environment>(new[] { stated.Parameters(Library, pins) })).IfNone(0);
            return Library.Table->bake_edit((material_bake*)address, program, owner, around, error);
        }, surroundings).Map(changed => changed ? Abandoned(_unfinished) : unit);

    public IO<Option<MaterialPlanes>> Follow(MaterialDesign design, Seq<MaterialProperty> properties = default, Option<MaterialInstance> instance = default)
        => _session.Newest(Edited(design, None, instance).Bind(_ => Pictured(Asked(properties), 1u, None)));

    internal IO<(SurfaceTexture Steps, material_difference Found)> Compared(MaterialDesign other, material_threshold least)
        => _session.InTurn((from left in IO.lift(() => Abandoned(_unfinished))
                            from steps in use(IO.lift(() => Library.Allocated(Extent, 1, TextureScalar.Float16, mapped: true)))
                            from found in _session.Beside(other, (address, second, instance, cancelled, share, error) => {
                                using PinnedMemory pins = new();
                                material_threshold visible = least;
                                material_difference difference;
                                scheduling_status status = Library.Table->bake_compare(
                                    (material_bake*)address, second, instance, &visible, Library.Address(steps, pins), cancelled, share, &difference, error);
                                return (status, difference);
                            }, [steps])
                            select (steps, found)).BracketFail());

    // --- [FORMING]

    private static Seq<MaterialProperty> Asked(Seq<MaterialProperty> properties) => properties.IsEmpty ? material_texel.Properties : properties.Distinct().Strict();

    public IO<MaterialMeasure> Measure(Seq<MaterialProperty> properties = default, Option<IProgress<double>> progress = default) => _session.InTurn(Measured(Asked(properties), progress));

    private IO<MaterialMeasure> Measured(Seq<MaterialProperty> asked, Option<IProgress<double>> progress)
        => Measuring(asked, 0u, progress).Map(found => new MaterialMeasure(found.Measure, asked));

    private IO<(material_measure Measure, double Share)> Measuring(Seq<MaterialProperty> asked, uint parts, Option<IProgress<double>> progress)
        => _session.Watched((address, cancelled, share, error) => {
            material_measure measure;
            ulong rows = asked.Fold(0ul, static (held, property) => held | property.Rows);
            scheduling_status status = Library.Table->bake_measure((material_bake*)address, rows, parts, cancelled, share, &measure, error);
            return (status, (measure, *share));
        }, nameof(Measure), progress);

    public IO<Unit> Write(MaterialWindow window, Option<IProgress<double>> progress = default) => _session.InTurn(Written(window, progress));

    private IO<Unit> Written(MaterialWindow window, Option<IProgress<double>> progress) => Writing(window, 0u, progress).Map(static _ => unit);

    private IO<double> Writing(MaterialWindow window, uint parts, Option<IProgress<double>> progress)
        => _session.Watched((address, cancelled, share, error) => (Sent(window, 0, parts, cancelled, share, address, error), *share), window, progress, window.Textures);

    public IO<Option<MaterialMeasure>> Advance(uint parts, Seq<MaterialProperty> properties = default)
        => IO.lift(() => Asked(properties)).Bind(asked => _session.InTurn(Measuring(asked, uint.Max(1u, parts), None)
            .Map(found => found.Share < 1d ? None : Some(new MaterialMeasure(found.Measure, asked)))));

    public IO<double> Advance(uint parts, MaterialWindow window) => _session.InTurn(Writing(window, uint.Max(1u, parts), None));

    internal IO<Unit> Recorded(nint commands, MaterialWindow window, Func<SurfaceTexture, Unit> read)
        => _session.InTurn(IO.lift(() => _session.Called((address, error) => Sent(window, commands, 0u, cancelled: null, share: null, address, error), window)
            .Map(_ => _session.Program.Pictures.Textures.Iter(texture => ignore(read(texture))))));

    private scheduling_status Sent(MaterialWindow window, nint commands, uint parts, uint* cancelled, double* share, nint address, void** error) {
        using PinnedMemory pins = new();
        material_window stated = window.Parameters(Library, pins);
        scheduling_status status = Library.Table->bake_write((material_bake*)address, &stated, (void*)commands, parts, cancelled, share, error);
        GC.KeepAlive(window);
        return status;
    }

    // --- [RESULTS]

    public IO<MaterialPlanes> Planes(Seq<MaterialProperty> properties = default, uint reduction = 1u, Option<IProgress<double>> progress = default)
        => _session.InTurn(Pictured(Asked(properties), reduction, progress));

    private IO<MaterialPlanes> Pictured(Seq<MaterialProperty> asked, uint reduction, Option<IProgress<double>> progress)
        => from planes in atomicIO(() => _unfinished.Value.Filter(held => held.Reduction == reduction && held.Asked == asked)).Bind(held => held.Match(
               Some: static left => IO.pure(left.Planes),
               None: () => Begun(asked, reduction, Part(progress, 0d, MeasureShare))))
           from written in planes.Textures.IsEmpty ? unitIO : Written(new MaterialWindow {
               Planes = planes.Textures.Map(static row => new MaterialPlane(row.Texture, row.Property)).Strict(), Reduction = reduction,
           }, Part(progress, MeasureShare, 1d - MeasureShare)) | @catch(static error => !error.IsCancellation, error =>
               IO.lift(() => Abandoned(_unfinished)).Bind(_ => IO.fail<Unit>(error)))
           from finished in atomicIO(() => _unfinished.Swap(static _ => None))
           select planes;

    private IO<MaterialPlanes> Begun(Seq<MaterialProperty> asked, uint reduction, Option<IProgress<double>> progress)
        => (from abandoned in IO.lift(() => Abandoned(_unfinished))
            from measure in Measured(asked, progress)
            from extent in IO.lift(PixelExtent.Validated(Extent.Width / (int)reduction, Extent.Height / (int)reduction))
            from textures in measure.Varying.MapM(property =>
                use(IO.lift(() => Library.Allocated(extent, property.Channel.Lanes, TextureScalar.Float32, mapped: false))).Map(texture => (property, texture)))
            let planes = new MaterialPlanes(extent, Placement, measure, textures)
            from begun in atomicIO(() => _unfinished.Swap(_ => Some(new Unfinished(asked, reduction, planes))))
            select planes).BracketFail();

    public IO<MaterialMaps> Maps(Seq<MaterialProperty> properties = default, Option<Rectangle> window = default, Option<IProgress<double>> progress = default)
        => _session.InTurn(window.Match(
            Some: area => Laid(area, MaterialValues.Empty, Asked(properties), static _ => None, progress),
            None: () => Measured(Asked(properties), Part(progress, 0d, MeasureShare)).Bind(measure =>
                Laid(Whole, measure.Constants, measure.Varying, measure.Range, Part(progress, MeasureShare, 1d - MeasureShare)))));

    private IO<MaterialMaps> Laid(Rectangle area, MaterialValues constants, Seq<MaterialProperty> varying, Func<MaterialProperty, Option<LaneRange>> covered, Option<IProgress<double>> progress)
        => from windows in IO.lift(() => Windows(area, varying))
           from blank in IO.lift(MaterialMaps.Of(Extent, area, Placement, constants, varying))
           from maps in windows.AsEnumerable().FoldM(blank, (held, window) =>
               (from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
                from targets in varying.MapM(property => use(Library.Texture(size, property.Channel.Lanes)).Map(texture => (Property: property, Texture: texture)))
                from written in Written(new MaterialWindow {
                    Planes = targets.Map(static target => new MaterialPlane(target.Texture, target.Property)).Strict(), First = window.Location,
                }, Part(progress, window, area))
                from planes in IO.lift(() => targets.Traverse(target =>
                    PropertyPlane.Of(target.Property, Extent, window, () => target.Texture.Texels<float>(), covered(target.Property))).As())
                from part in IO.lift(MaterialMaps.Of(constants, planes))
                from laid in IO.lift(() => held.With(part))
                select laid).Bracket())
           select maps;

    public IO<Unit> Archive(
        Stream stream, Seq<MaterialProperty> properties = default, MaterialExr? format = null, Option<MapPlacement> placement = default, Option<Rectangle> window = default,
        Option<IProgress<double>> progress = default)
        => _session.InTurn(from measure in Measured(properties.IsEmpty
                               ? material_texel.Properties + toSeq(MaterialListing.Current.Channels).Filter(static channel => channel.Derived).Map(static channel => channel.Property) : Asked(properties),
                               Part(progress, 0d, MeasureShare))
                           let stored = measure.Varying.IsEmpty ? measure.Properties.Take(1).Strict() : measure.Varying
                           let area = window.IfNone(Whole)
                           from height in IO.lift(() => Windows(area, stored).Map(static windows => windows[0].Height))
                           let formed = Followed(area, measure, stored, height, Part(progress, MeasureShare, 1d - MeasureShare))
                           from saved in (format ?? new()).Write(stream, placement.IfNone(Placement), measure.Constants, stored.Map(property => (property,
                               new PixelReader(Extent, area, new PixelContent.Values(), region => formed(region).Bind(maps => maps.Stream(property).Read(region))), measure.Range(property))).Strict())
                           select saved);

    private Func<Rectangle, IO<MaterialMaps>> Followed(Rectangle whole, MaterialMeasure measure, Seq<MaterialProperty> stored, int height, Option<IProgress<double>> progress) {
        Atom<Option<MaterialMaps>> formed = Atom(Option<MaterialMaps>.None);
        return region => IO.lift(() => formed.Value.Filter(held => held.Window.Contains(region))).Bind(found => found.Match(Some: IO.pure, None: () =>
            from dropped in IO.lift(() => formed.Swap(static _ => None))
            let area = region with { Height = int.Min(int.Max(height, region.Height), whole.Bottom - region.Y) }
            from maps in Laid(area, measure.Constants, stored, measure.Range, Part(progress, area, whole))
            from held in IO.lift(() => formed.Swap(_ => Some(maps)))
            select maps));
    }

    private Fin<Seq<Rectangle>> Windows(Rectangle area, Seq<MaterialProperty> varying) {
        int across = int.Min(area.Width, Library.LargestSide);
        return varying.IsEmpty ? Seq<Rectangle>() : Library.Rows(across, varying.Map(static property => property.Channel.Lanes).Strict(), share: 4).Map(held => {
            int down = (int)long.Clamp(held, 1L, int.Min(area.Height, Library.LargestSide));
            return toSeq(from y in Enumerable.Sequence(area.Top, area.Bottom - 1, down)
                         from x in Enumerable.Sequence(area.Left, area.Right - 1, across)
                         select Rectangle.Intersect(area, new Rectangle(x, y, across, down))).Strict();
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LampEmitters {
    extension(LampEmitter lamp) {
        public static LampEmitter Measured(UnitsNet.Length shortest, UnitsNet.Length interval, Seq<float> power) {
            int bins = int.Min(power.Count, Unsafe.SizeOf<shading_spectrum_table>() / sizeof(float) - 2);
            float step = float.Max(power.Count - 1, 1) / float.Max(bins - 1, 1);
            return new() {
                Spectrum = LampSpectrum.Sampled, Sampled = new() { Shortest = shortest, Interval = interval * step, Values = toSeq(Range(0, bins)).Map(Between).Strict() },
            };

            float Between(int bin) {
                (float sum, float weight) = power.Map((held, at) => (Power: held, Share: float.Max(0f, 1f - float.Abs(at - bin * step) / step)))
                    .Fold((Sum: 0f, Weight: 0f), static (total, row) => (total.Sum + row.Share * row.Power, total.Weight + row.Share));
                return sum / weight;
            }
        }

        internal shading_lamp Parameters => new() {
            spectrum = (shading_lamp_spectrum)lamp.Spectrum, temperature = (float)lamp.Temperature.Kelvins, sampled = new() {
                shortest = (float)lamp.Sampled.Shortest.Micrometers, interval = (float)lamp.Sampled.Interval.Micrometers, values = lamp.Sampled.Values.ToArray(),
            },
        };
    }
}
