using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A drawing kept traced on the GPU for as long as it shows, which a host blends into passes of its own, changes in place and asks what lies under a pointer. A renderer draws the picture of a view without one")]
public sealed unsafe class VectorPicture(MetalRenderer renderer) : IDisposable {
    [Description("What the picture holds. Its digest is 0 until the whole view is traced. Pending is what changed since the last blend, none where the whole view is due")]
    private sealed record Trace(NativeResource Picture, VectorView Source, VectorDrawing.Shape[] Shapes, int[] Owners) {
        public UInt128 Digest { get; init; }
        public required vector_view Whole { get; init; }
        public required vector_view Shown { get; init; }
        public Option<vector_change> Pending { get; init; }
    }

    private delegate scheduling_status PictureCall(vector_picture* picture, void** error);

    private static readonly ConditionalWeakTable<MetalRenderer, ConditionalWeakTable<VectorView, VectorPicture>> s_drawn = [];
    private static readonly vector_change s_unchanged = new() { bounds = new Vector4(float.PositiveInfinity, float.PositiveInfinity, float.NegativeInfinity, float.NegativeInfinity) };

    private readonly Lock _using = new();
    private Option<Trace> _traced;
    private Seq<(Picture Paint, Option<ColorEncoding> Page, IMTLTexture Texture)> _paints;

    [Description("Sets of views retained for this picture. Zero keeps the two most recent, so hits can use the whole view between a partial redraw and its blend")]
    public uint ViewCapacity { get; init; }

    // --- [PICTURES]

    internal static Fin<Work> Lowered(VectorView view)
        => VectorRows.Of(view).Map(rows => {
            using PinnedMemory pins = new();
            Seq<(Picture Paint, Picture Stored)> paints = rows.Paints;
            UInt128 digest = rows.Stated(pins, []).Digest;
            return (Work)new Work.Render(
                hash => hash.Appended((new XxHash128(), []), (nameof(VectorDrawing), digest, view.Reading, paints.Map(static row => row.Stored).Strict())),
                (scope, node) => {
                    return view.Reading is VectorReading.Shape
                        ? scope.Numbered(node, view.Extent, Drawn).Map(static texture => new Made(texture))
                        : scope.Produced(node, view.Extent, destination => Drawn(destination.Texture)).Map(static image => new Made(image));

                    IO<Unit> Drawn(IMTLTexture target)
                        => from textures in paints.MapM(row => scope.Texture(row.Stored).Map(texture => (row.Paint, Texture: texture)))
                           from written in IO.lift(() => s_drawn.GetOrCreateValue(scope.Renderer).GetValue(view, _ => new VectorPicture(scope.Renderer)).Written(scope.Stream, rows, textures, target))
                           select written;
                });
        });

    private static vector_picture_role Primary(VectorView view) => view.InkCount is 0 ? vector_picture_role.color : vector_picture_role.inks;

    private Fin<Unit> Written(CommandStream stream, VectorRows rows, Seq<(Picture Paint, IMTLTexture Texture)> textures, IMTLTexture target) {
        vector_picture_role role = rows.Source.Reading switch {
            VectorReading.Ink => Primary(rows.Source),
            VectorReading.LaterInks => vector_picture_role.later_inks,
            VectorReading.Coverage => vector_picture_role.coverage,
            VectorReading.Distance => vector_picture_role.distance,
            VectorReading.MultichannelDistance => vector_picture_role.multichannel_distance,
            VectorReading.Stroke => vector_picture_role.stroke,
            VectorReading.Shape => vector_picture_role.identity,
        };
        vector_results results = default;
        vector_results* written = &results;
        ((void**)written)[(uint)role] = (void*)(nint)target.Handle;
        lock (_using)
            return Traced(rows, textures, role, waits: stream.Purpose is not CommandPurpose.Lent).Bind(trace => trace.Picture.Retained(address =>
                GraphicsSession.Written(stream, nameof(VectorDrawing), (commands, retained, error) => NativeMethods.vector_picture_draw((vector_picture*)address, written, commands, retained, error))));
    }

    // --- [TRACING]

    [Description("""
        Traces a view, and answers the pixels the next blend draws, over ground the caller lays there again. A view as it was takes no time. Its colors blend in the encoding of the pass.
        That is the whole view, or partly what looks different since the last blend where nothing but the drawing has changed, and none where that shows no change
        """)]
    public IO<Option<Rectangle>> Prepare(VectorView view, bool partly = false)
        => from blended in IO.lift(Fault.Unless(view.InkCount > 0 || view.Page == view.Encoding, ImagingReason.Unsupported, view.Encoding))
           from rows in IO.lift(() => VectorRows.Of(view))
           let page = view.InkCount is 0 ? Some(view.Page) : Option<ColorEncoding>.None
           from textures in rows.Paints.MapM(row => Painted(row, page))
           from shown in IO.lift(() => {
               lock (_using)
                   return Shown(rows, textures.Map(static row => (row.Paint, row.Texture)), partly).Map(trace => {
                       (_traced, _paints) = (Some(trace), textures);
                       return Place(trace.Shown);
                   });
           })
           select shown;

    private IO<(Picture Paint, Option<ColorEncoding> Page, IMTLTexture Texture)> Painted((Picture Paint, Picture Stored) row, Option<ColorEncoding> page)
        => _paints.Find(held => ReferenceEquals(held.Paint, row.Paint) && held.Page == page).Match(Some: IO.pure, None: () =>
            (from frame in renderer.Rendered(row.Stored)
             from lease in use(IO.lift(() => renderer.Textures.Leased(frame)))
             select (row.Paint, Page: page, Texture: lease.Detached())).Bracket());

    private Fin<Trace> Shown(VectorRows rows, Seq<(Picture Paint, IMTLTexture Texture)> textures, bool partly) {
        return _traced.Filter(held => partly && held.Source with { Drawing = rows.Source.Drawing } == rows.Source).Match(Some: Changed, None: () =>
            Traced(rows, textures, Primary(rows.Source), waits: true).Map(static trace => trace with { Shown = trace.Whole, Pending = None }));

        Fin<Trace> Changed(Trace held) {
            using PinnedMemory pins = new();
            (vector_drawing drawing, vector_view whole, _) = rows.Stated(pins, textures);
            return from exchanged in Exchanged(rows, drawing, whole)
                   let pending = held.Pending.Map(before => Joined(before, exchanged.Change))
                   let part = pending.Map(change => NativeMethods.vector_view_changed(whole, change)).IfNone(whole)
                   from prepared in Place(part).Traverse(_ => Prepared(exchanged.Trace.Picture, part, Primary(rows.Source))).As()
                   select exchanged.Trace with { Shown = part, Pending = pending };
        }

        static vector_change Joined(vector_change before, vector_change after) {
            (Vector4 least, Vector4 greatest) = (Vector4.Min(before.bounds, after.bounds), Vector4.Max(before.bounds, after.bounds));
            return new() {
                bounds = new Vector4(least.X, least.Y, greatest.Z, greatest.W),
                margin = float.Max(before.margin, after.margin), viewport_margin = float.Max(before.viewport_margin, after.viewport_margin),
            };
        }
    }

    private static Option<Rectangle> Place(vector_view part)
        => part.extent[0] is 0 ? None : Some(new Rectangle((int)part.place[0], (int)part.place[1], (int)part.extent[0], (int)part.extent[1]));

    private Fin<Trace> Held() {
        lock (_using)
            return _traced.ToFin(Fault.Of(MetalReason.Missing, nameof(Prepare)));
    }

    private Fin<Trace> Traced(VectorRows rows, Seq<(Picture Paint, IMTLTexture Texture)> textures, vector_picture_role role, bool waits) {
        using PinnedMemory pins = new();
        (vector_drawing drawing, vector_view view, UInt128 digest) = rows.Stated(pins, textures);
        return _traced.Filter(held => held.Digest == digest).Map(Fin.Succ).IfNone(() =>
            from allowed in Fault.Unless(waits, MetalReason.Unsupported, nameof(VectorDrawing))
            from exchanged in Exchanged(rows, drawing, view)
            from prepared in Prepared(exchanged.Trace.Picture, view, role)
            let trace = exchanged.Trace with { Digest = digest }
            let traced = ignore(_traced = Some(trace))
            select trace);
    }

    private Fin<Unit> Prepared(NativeResource picture, vector_view view, vector_picture_role role) {
        vector_view* shown = &view;
        return Called(picture, nameof(VectorView), (address, error) => {
            vector_preparation preparation = new() { picture = address, views = shown, view_count = 1, capacity = ViewCapacity, wanted = 1u << (int)role };
            return NativeMethods.vector_picture_prepare(&preparation, 1, error);
        });
    }

    private static Fin<Unit> Called(NativeResource picture, object subject, PictureCall call)
        => picture.Retained(address => {
            void* error = null;
            return call((vector_picture*)address, &error).Answered(error, subject);
        });

    private Fin<(Trace Trace, vector_change Change)> Exchanged(VectorRows rows, vector_drawing drawing, vector_view view) {
        vector_drawing* stated = &drawing;
        vector_change change = default;
        vector_change* changed = &change;
        return _traced.Match(
            Some: held => Called(held.Picture, nameof(VectorDrawing), (address, error) => NativeMethods.vector_picture_update(address, stated, changed, error)).Map(_ => held.Picture),
            None: () => GraphicsSession.Of(renderer).Bind(session => session.Native.Retained(address => {
                vector_picture* picture = null;
                vector_picture** made = &picture;
                void* error = null;
                return NativeMethods.vector_picture_create((graphics_session*)address, stated, made, &error).Answered(error, nameof(VectorDrawing))
                    .Map(_ => new NativeResource((nint)(*made), static held => NativeMethods.vector_picture_destroy((vector_picture*)held)));
            }))).Map(picture => {
                Trace trace = new(picture, rows.Source, [.. rows.Shapes], [.. rows.Owners]) { Whole = view, Shown = view };
                _traced = Some(trace);
                return (trace, *changed);
            });
    }

    // --- [HITS]

    [Description("""
        Shapes that show at each of these places, in pixels of the whole picture as a pointer gives them, from the topmost down and within their clips and masks. A fill and a stroke of one shape count once.
        Each comes with its place among VectorDrawing.Shapes, from 1, the pixels to the edge of what shows of it, negative inside, and the unit direction out of it, 0 where that edge lies past the reach.
        A reach above 0 also finds what lies as many pixels beside a place
        """)]
    public IO<Seq<Seq<(VectorDrawing.Shape Shape, int Place, float Distance, Vector2 Direction)>>> Hits(Seq<Vector2> places, int most = 1, float reach = 0f)
        => places.IsEmpty ? IO.pure(Seq<Seq<(VectorDrawing.Shape Shape, int Place, float Distance, Vector2 Direction)>>())
            : (from held in IO.lift(Held)
               let rows = most * held.Shapes.Aggregate(1, static (inks, shape) => int.Max(inks, shape.Inks.Count))
               from points in use(IO.lift(() => renderer.Textures.Leased<Vector2>(places.ToArray())))
               from found in use(IO.lift(() => renderer.Textures.Leased((nuint)(places.Count * rows) * (nuint)sizeof(vector_hit), MTLResourceOptions.StorageModeShared | MTLResourceOptions.HazardTrackingModeTracked)))
               from asked in IO.lift(() => {
                   lock (_using)
                       return from now in Held()
                              from whole in Prepared(now.Picture, now.Whole, Primary(now.Source))
                              from asked in Asked(now.Picture, new vector_query { point_count = (uint)places.Count, hit_count = (uint)rows, reach = reach }, points.Buffer, found.Buffer)
                              select now;
               })
               select Named(asked, new ReadOnlySpan<vector_hit>((void*)found.Buffer.Contents, places.Count * rows), rows, most)).Bracket();

    private static Seq<Seq<(VectorDrawing.Shape Shape, int Place, float Distance, Vector2 Direction)>> Named(Trace trace, ReadOnlySpan<vector_hit> found, int rows, int most)
        => toSeq(found.ToArray().Chunk(rows)).Map(row => toSeq(row.TakeWhile(static hit => hit.copy != NativeMethods.vector_none)
            .GroupBy(hit => trace.Owners[(int)hit.node]).Select(static inks => (Place: inks.Key, Hit: inks.MinBy(static hit => hit.distance))).Take(most)
            .Select(hit => (Shape: trace.Shapes[hit.Place - 1], hit.Place, Distance: hit.Hit.distance, Direction: hit.Hit.direction))).Strict()).Strict();

    private static Fin<Unit> Asked(NativeResource picture, vector_query query, IMTLBuffer points, IMTLBuffer hits) {
        vector_query* asked = &query;
        return Called(picture, nameof(Hits), (address, error) => NativeMethods.vector_picture_query(address, asked, (void*)(nint)points.Handle, (void*)(nint)hits.Handle, commands: null, retained: null, error));
    }

    // --- [BLENDING]

    [Description("Blends the pixels last prepared over the first color of an open pass. The pass keeps its pipeline, bindings, viewport, depth state and culling")]
    public Fin<Unit> Blend(IMTLRenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass) => Blend((INativeObject)encoder, commands, pass);

    [Description("Blends the pixels last prepared over the first color of an open pass of Metal 4. The pass keeps its pipeline, bindings, viewport, depth state and culling")]
    public Fin<Unit> Blend(IMTL4RenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass) => Blend((INativeObject)encoder, commands, pass);

    private Fin<Unit> Blend(INativeObject encoder, GpuCommands commands, PassAttachments pass) {
        scheduling_attachments attachments = new() { depth_format = (uint)pass.Depth, stencil_format = (uint)pass.Stencil, sample_count = (uint)pass.Samples };
        foreach ((int index, MTLPixelFormat format) in pass.Colors.Index())
            attachments.color_formats[index] = (uint)format;
        scheduling_attachments* stated = &attachments;
        lock (_using)
            return from held in Held()
                   from drawn in Place(held.Shown).Traverse(_ => Prepared(held.Picture, held.Shown, vector_picture_role.color).Bind(_ => Called(held.Picture, nameof(PassAttachments), Drawn))).As()
                   select ignore(_traced = Some(held with { Pending = Some(s_unchanged) }));

        scheduling_status Drawn(vector_picture* picture, void** error) {
            void* retained = null;
            scheduling_commands into = new() { current = (void*)(nint)encoder.Handle, attachments = stated };
            scheduling_status status = NativeMethods.vector_picture_draw(picture, results: null, &into, &retained, error);
            ignore(Optional(Runtime.GetNSObject<NSObject>((nint)retained, owns: true)).Iter(owner => commands.Keep(owner)));
            return status;
        }
    }

    public void Dispose() {
        lock (_using) {
            ignore(_traced.Iter(static held => held.Picture.Dispose()));
            _traced = None;
        }
    }
}

[Description("A drawing as the rows native code reads")]
internal sealed class VectorRows {
    private readonly record struct Space(UnitsNet.Length Unit, double Scale) {
        internal Space Within(Matrix3x2 placement, UnitsNet.Length unit) => new(unit, Scale * double.Sqrt(double.Abs(placement.GetDeterminant())));
    }

    private const int LevelSteps = 1 << 8;

    private static readonly vector_node s_plain = new() { transform = Matrix3x2.Identity, opacity = 1f };
    private static readonly vector_group s_open = new() { clip = NativeMethods.vector_none, mask_backdrop = Vector4.UnitW };

    private static readonly VectorPaint s_solid = Css.Black;

    private readonly ColorEncoding _page;
    private readonly Func<Vector4, Vector4> _encode;
    private readonly Dictionary<VectorPath, uint> _outlined = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<uint, Picture> _images = [];
    private readonly Lazy<(vector_path[] Paths, VectorVerb[] Verbs, Vector2[] Points, float[] Weights)> _outlines;

    private readonly List<VectorPath> _paths = [];
    private readonly List<vector_node> _nodes = [];
    private readonly List<vector_shape> _shapes = [];
    private readonly List<vector_group> _groups = [];
    private readonly List<vector_instances> _instances = [];
    private readonly List<vector_placement> _placements = [];
    private readonly List<vector_stroke> _strokes = [];
    private readonly List<float> _dashes = [];
    private readonly List<vector_station> _stations = [];
    private readonly List<vector_paint> _paints = [];
    private readonly List<vector_stop> _stops = [];
    private readonly List<vector_mesh_point> _meshPoints = [];
    private readonly List<vector_color_site> _sites = [];
    private readonly List<float> _levels = [];

    internal VectorView Source { get; }

    [Description("Shapes in the order they are drawn, without those inside a mask or a pattern")]
    internal List<VectorDrawing.Shape> Shapes { get; } = [];

    [Description("For each node the place of the shape it draws, from 1, by which a hit names it")]
    internal List<int> Owners { get; } = [];

    private Vector2 Viewport => Source.Viewport.IfNone(Source.Extent).Point(Vector2.One);

    [Description("Pictures the paints read, each with the one in the colors of the page")]
    internal Seq<(Picture Paint, Picture Stored)> Paints
        => toSeq(_images.Values.Distinct<Picture>(ReferenceEqualityComparer.Instance))
            .Map(paint => (paint, Source.InkCount is 0 ? paint.Converted(paint.Content.Encoding.IfNone(Source.Encoding), _page) : paint)).Strict();

    private VectorRows(VectorView source) {
        (Source, _page, _encode) = (source, source.Page, ColorEncoding.Linear(source.Page.Gamut).Transform(source.Page));
        _outlines = new(() => VectorDrawing.Outlines(toSeq(_paths)));
    }

    internal static Fin<VectorRows> Of(VectorView source) {
        VectorRows rows = new(source);
        return from placed in Fault.Unless(source.Corner is { X: >= 0, Y: >= 0 }, ImagingReason.Range, source.Corner)
               from drawn in rows.Drawn(source.Drawing, new Space(VectorDrawing.UserUnit, 1d))
               select rows;
    }

    // --- [RECORDS]

    internal unsafe (vector_drawing Drawing, vector_view View, UInt128 Digest) Stated(PinnedMemory pins, Seq<(Picture Paint, IMTLTexture Texture)> textures) {
        Matrix4x4 placement = Source.Placement;
        vector_view view = new() {
            transform = new packed_float3x3 {
                c0 = new Vector3(placement.M11, placement.M12, placement.M14), c1 = new Vector3(placement.M21, placement.M22, placement.M24),
                c2 = new Vector3(placement.M41, placement.M42, placement.M44),
            },
            viewport = Viewport, flatness = Source.Flatness, dither = Source.Dither, strokes = Source.Reading is VectorReading.Stroke ? 1u : 0u,
            spread = Source.Reading is VectorReading.Distance or VectorReading.MultichannelDistance or VectorReading.Stroke ? Source.Reach : 0f,
        };
        (view.origin[0], view.origin[1]) = ((uint)Source.Corner.X, (uint)Source.Corner.Y);
        (view.extent[0], view.extent[1]) = ((uint)Source.Extent.Width, (uint)Source.Extent.Height);
        shading_color_encoding encoding = _page.Stored;
        XxHash128 digest = new XxHash128().Bytes(MemoryMarshal.AsBytes(new ReadOnlySpan<vector_view>(in view))).Integer((uint)encoding.primaries).Integer((uint)encoding.transfer)
            .Integer(Source.InkCount).Integer((uint)Source.Process);
        (vector_path[] paths, VectorVerb[] verbs, Vector2[] points, float[] weights) = _outlines.Value;
        vector_drawing drawing = new() {
            paths = new vector_paths {
                paths = Held(paths), path_count = (nuint)paths.Length, verbs = Held(verbs), verb_count = (nuint)verbs.Length,
                points = Held(points), point_count = (nuint)points.Length, weights = Held(weights), weight_count = (nuint)weights.Length,
            },
            nodes = Held(_nodes), node_count = (nuint)_nodes.Count, shapes = Held(_shapes), shape_count = (nuint)_shapes.Count,
            groups = Held(_groups), group_count = (nuint)_groups.Count, instances = Held(_instances), instances_count = (nuint)_instances.Count,
            placements = Held(_placements), placement_count = (nuint)_placements.Count, strokes = Held(_strokes), stroke_count = (nuint)_strokes.Count,
            dashes = Held(_dashes), dash_count = (nuint)_dashes.Count, stations = Held(_stations), station_count = (nuint)_stations.Count,
            paints = Held(_paints.Select((paint, row) => paint with { image = new shading_texture_table { handle = Handle((uint)row) } })), paint_count = (nuint)_paints.Count,
            stops = Held(_stops), stop_count = (nuint)_stops.Count, mesh_points = Held(_meshPoints), mesh_point_count = (nuint)_meshPoints.Count,
            sites = Held(_sites), site_count = (nuint)_sites.Count,
            levels = Held(_levels), level_count = (nuint)_levels.Count, images = (void**)Held(textures.Map(static row => (nint)row.Texture.Handle)), image_count = (nuint)textures.Count,
            encoding = encoding, inks = (uint)Source.InkCount, process = Source.Process,
        };
        return (drawing, view, digest.GetCurrentHashAsUInt128());

        ulong Handle(uint row)
            => _images.TryGetValue(row, out Picture? paint) ? textures.Find(held => ReferenceEquals(held.Paint, paint)).Map(static held => held.Texture.GpuResourceId.Impl).IfNone(0ul) : 0ul;

        T* Held<T>(IEnumerable<T> rows) where T : unmanaged {
            T[] held = [.. rows];
            ignore(digest.Bytes(MemoryMarshal.AsBytes(held.AsSpan())));
            return pins.Of<T>(held);
        }
    }

    private static uint Added<T>(List<T> rows, T row) {
        rows.Add(row);
        return (uint)rows.Count - 1u;
    }

    private static Vector2 Point(Complex at) => new((float)at.Real, (float)at.Imaginary);

    // --- [NODES]

    private static Fin<Unit> Each<T>(Seq<T> items, Func<T, Fin<Unit>> step) => items.FoldM(unit, (_, item) => step(item)).As();

    private uint Noded(vector_node node) {
        Owners.Add(Shapes.Count);
        return Added(_nodes, node);
    }

    private Fin<Unit> Drawn(VectorDrawing drawing, Space around, bool within = false) {
        (Matrix3x2 placement, UnitsNet.Length one) = drawing.Placed(around.Unit);
        Space inside = around.Within(placement, one);
        vector_node node = new() { transform = placement, opacity = drawing.Opacity, blend_mode = drawing.Blend.Code() };
        return drawing switch {
            VectorDrawing.Shape shape => Inks(shape),
            VectorDrawing.Group group => Grouped(node, s_open with { isolated = (ushort)group.Isolated.Flag }, group.Mask, inside, () => Each(group.Drawings, inner => Drawn(inner, inside, within))),
        };

        Fin<Unit> Inks(VectorDrawing.Shape shape) {
            Shapes.AddRange(within ? [] : [shape]);
            bool alone = shape.Inks.Count is 1 || (shape.Opacity == Fraction.MaxValue && shape.Blend == BlendingMode.Normal);
            return shape.Mask.IsNone && alone ? Laid(node) : Grouped(node, s_open with { isolated = 1 }, shape.Mask, inside, () => Laid(s_plain));

            Fin<Unit> Laid(vector_node bare)
                => Each(shape.Inks, ink => within || Source.Reading is not VectorReading.Shape ? Inked(bare, shape, ink, inside) : ink switch {
                    VectorPaint => Inked(bare with { id = shape.Number.IfNone((uint)Shapes.Count) }, shape, s_solid, inside),
                    VectorStroke stroke => Inked(bare with { id = shape.Number.IfNone(0u) }, shape, stroke with { Paint = s_solid }, inside),
                });
        }
    }

    private Fin<Unit> Grouped(vector_node node, vector_group unmasked, Option<VectorMask> mask, Space inside, Func<Fin<Unit>> content) {
        int row = (int)Added(_groups, unmasked);
        return Enclosed(node with { kind = vector_node_kind.group, item = (uint)row }, first =>
            from masked in mask.Traverse(held => from keyed in Keyed(unmasked, held)
                                                 from drawn in Drawn(held.Drawing, inside, within: true)
                                                 select keyed with { mask_count = (uint)(_nodes.Count - first) }).As()
            let settled = _groups[row] = masked.IfNone(unmasked)
            from drawn in content()
            select drawn);
    }

    private Fin<Unit> Enclosed(vector_node node, Func<int, Fin<Unit>> content) {
        int row = (int)Noded(node);
        return content(row + 1).Map(_ => {
            _nodes[row] = node with { count = (uint)(_nodes.Count - row - 1) };
            return unit;
        });
    }

    // --- [MASKS]

    private Fin<vector_group> Keyed(vector_group group, VectorMask mask) {
        Option<(vector_mask_source Source, Vector3 Weights)> read = mask.Key switch {
            { Or.IsNone: true, Measure: PixelMeasure.Coverage } => (vector_mask_source.opacity, Vector3.Zero),
            { Or.IsNone: true, Covering: true, Measure: PixelMeasure.Light, Axis: var axis } => (vector_mask_source.luminance, axis),
            { Or.IsNone: true, Covering: true, Measure: PixelMeasure.Red } => (vector_mask_source.luminance, Vector3.UnitX),
            { Or.IsNone: true, Covering: true, Measure: PixelMeasure.Green } => (vector_mask_source.luminance, Vector3.UnitY),
            { Or.IsNone: true, Covering: true, Measure: PixelMeasure.Blue } => (vector_mask_source.luminance, Vector3.UnitZ),
            _ => None,
        };
        uint first = (uint)_levels.Count;
        _levels.AddRange(mask.Key.Levels.ToSeq().Bind(levels => toSeq(Range(0, LevelSteps + 1)).Map(step => Share(mask.Key, levels, (float)step / LevelSteps))));
        return read.ToFin(Fault.Of(ImagingReason.Unsupported, mask.Key)).Map(held => group with {
            mask_source = held.Source,
            mask_weights = held.Weights,
            mask_inverted = (ushort)mask.Inverted.Flag,
            first_level = first,
            level_count = (uint)_levels.Count - first,
        });
    }

    private static float Share(MaskKey key, LevelRange levels, float value) {
        float read = key.Stops ? float.Log2(float.Max(value, float.ScaleB(1f, -24))) : value;
        float within = Risen(read - levels.Low) * Risen(levels.High - read);
        return key.Outside ? 1f - within : within;

        float Risen(float inside) {
            float share = key.Softness > 0f ? float.Clamp((inside / key.Softness + 1f) / 2f, 0f, 1f) : inside >= 0f ? 1f : 0f;
            return share * share * share * (share * (share * 6f - 15f) + 10f);
        }
    }

    // --- [INKS]

    private Fin<Unit> Inked(vector_node node, VectorDrawing.Shape shape, VectorInk ink, Space inside)
        => ink switch {
            VectorPaint.Pattern pattern => Repeated(node, s_open with { clip = Outlined(shape.Path), clip_rule = shape.Rule }, None, pattern, inside),
            VectorPaint paint => Shaped(node, new vector_shape { stroke = NativeMethods.vector_none, fill_rule = shape.Rule }, shape.Path, paint),
            VectorStroke { Paint: VectorPaint.Pattern pattern } stroke => Repeated(node, s_open with { clip = Outlined(Around(shape.Path, Reach(stroke, inside))) },
                new VectorMask(new VectorDrawing.Shape(shape.Path, stroke with { Paint = Css.White })), pattern, inside),
            VectorStroke stroke => Shaped(node, new vector_shape { stroke = Stroked(stroke, inside) }, shape.Path, stroke.Paint),
        };

    private Fin<Unit> Shaped(vector_node node, vector_shape shape, VectorPath path, VectorPaint paint)
        => from first in Painted(paint)
           from later in Each(toSeq(Range(0, (Source.InkCount - 1) / 3)), index => Painted(paint.LaterInks.At(index)
               .IfNone(() => paint with { Tint = Css.Black.WithAlpha(paint.Tint.Alpha.A) })).Map(static _ => unit))
           let placed = shape with { path = Outlined(path), paint = first, overprint = paint.Overprint }
           select ignore(Noded(node with { kind = vector_node_kind.shape, item = Added(_shapes, placed) }));

    private Fin<Unit> Repeated(vector_node node, vector_group group, Option<VectorMask> mask, VectorPaint.Pattern pattern, Space inside)
        => Grouped(node, group with { isolated = 1 }, mask, inside, () => {
            uint placed = Added(_placements, new vector_placement { transform = Matrix3x2.Identity, tint = Straight(pattern.Tint) });
            uint item = Added(_instances, new vector_instances {
                first_placement = placed, placement_count = 1, step = Matrix3x2.Identity, column = Point(pattern.Across), row = Point(pattern.Down),
            });
            return Enclosed(s_plain with { transform = pattern.Transform, kind = vector_node_kind.instances, item = item }, _ => Drawn(pattern.Cell, inside.Within(pattern.Transform, inside.Unit), within: true));
        });

    private static VectorPath Around(VectorPath path, double reach)
        => path.Bounds.Map(box => {
            (Complex low, Complex high) = (new Complex(box.Min.X - reach, box.Min.Y - reach), new Complex(box.Max.X + reach, box.Max.Y + reach));
            return new VectorPath(new VectorSubpath(low, [
                new VectorSegment.Line(new Complex(high.Real, low.Imaginary)), new VectorSegment.Line(high), new VectorSegment.Line(new Complex(low.Real, high.Imaginary)),
            ], Closed: true));
        }).IfNone(static () => new VectorPath());

    private uint Outlined(VectorPath path) => _outlined.TryGetValue(path, out uint held) ? held : _outlined[path] = Added(_paths, path);

    // --- [STROKES]

    private float Pixels(UnitsNet.Length length) {
        Matrix4x4 shown = Source.Projection;
        return (float)((length / Source.Pixel).ToDouble() * double.Sqrt(double.Abs((double)shown.M11 * shown.M22 - (double)shown.M12 * shown.M21)));
    }

    private unsafe double Reach(VectorStroke stroke, Space inside) {
        (vector_stroke pen, _, vector_station[] stations) = Measured(stroke, inside);
        double scale = stroke.Unit switch {
            VectorUnit.User => 1d,
            VectorUnit.Drawing => inside.Scale,
            _ => inside.Scale * Source.Scale * Pixels(VectorDrawing.UserUnit),
        };
        fixed (vector_station* rows = stations)
            pen.excursion = NativeMethods.vector_stroke_excursion(pen.width, rows, (nuint)stations.Length);
        return NativeMethods.vector_stroke_margin(pen, Viewport) / scale;
    }

    private uint Stroked(VectorStroke stroke, Space inside) {
        (vector_stroke pen, float[] dashes, vector_station[] stations) = Measured(stroke, inside);
        (pen.first_dash, pen.first_station) = ((uint)_dashes.Count, (uint)_stations.Count);
        _dashes.AddRange(dashes);
        _stations.AddRange(stations);
        return Added(_strokes, pen);
    }

    private (vector_stroke Pen, float[] Dashes, vector_station[] Stations) Measured(VectorStroke stroke, Space inside) {
        Func<UnitsNet.Length, float> length = stroke.Unit switch {
            VectorUnit.User => drawn => (float)(drawn / inside.Unit).ToDouble(),
            VectorUnit.Drawing => static drawn => (float)(drawn / VectorDrawing.UserUnit).ToDouble(),
            VectorUnit.Pixels => Pixels,
            _ => drawn => (float)(drawn / stroke.ViewportSpan).ToDouble(),
        };
        (Seq<double> dashes, double phase) = stroke.Dashed(run => length(run));
        vector_stroke pen = new() {
            width = length(stroke.Width), miter_limit = float.Max(1f, stroke.MiterLimit), tip = stroke.Tip.Parameters(length),
            start = End(stroke.Start), end = End(stroke.End), dash_phase = (float)phase, dash_fade = length(stroke.DashFade), dash_fit = stroke.FitDashes.Flag,
            dash_count = (uint)dashes.Count, station_count = (uint)stroke.Stations.Count, join = stroke.Join, unit = stroke.Unit,
        };
        return (pen, [.. dashes.Map(static run => (float)run)], [.. stroke.Stations.Map(at => new vector_station {
            position = at.At, left = at.Left, right = at.Right, tip = at.Tip.Map(tip => tip.Parameters(length)).IfNone(pen.tip),
        })]);

        vector_end End(VectorEnd end) => new() {
            cap = end.Cap, reach = length(end.Reach), stray = end.Stray, arrow = new Vector2(length(end.Arrow.HalfWidth), length(end.Arrow.HalfLength)), arrow_lean = end.Arrow.Lean,
        };
    }

    // --- [PAINTS]

    private Vector4 Straight(Unicolour color) => Source.InkCount is 0 ? _encode(_page.Gamut.Linear(color))
        : new Vector4((float)color.Rgb.R, (float)color.Rgb.G, (float)color.Rgb.B, (float)color.Alpha.A);

    private Fin<uint> Painted(VectorPaint paint)
        => paint switch {
            VectorPaint.Solid solid => Plain(solid, solid.Color),
            VectorPaint.Gradient gradient => Ramped(gradient),
            VectorPaint.Mesh mesh => Mixed(mesh.Space).ToFin(Fault.Of(ImagingReason.Unsupported, mesh.Space)).Map(space => {
                uint first = (uint)_meshPoints.Count;
                _meshPoints.AddRange(mesh.Points.Map(point => new vector_mesh_point {
                    position = Point(point.Position), leading = Point(point.Leading), top = Point(point.Top), trailing = Point(point.Trailing), bottom = Point(point.Bottom), color = Straight(point.Color),
                }));
                return Placed(mesh, Matrix3x2.Identity, new vector_paint {
                    kind = vector_paint_kind.mesh, first = first, count = (uint)mesh.Points.Count, columns = (ushort)mesh.Columns, smoothness = mesh.Smoothness, mixing = space,
                });
            }),
            VectorPaint.Freeform freeform => Mixed(freeform.Space).ToFin(Fault.Of(ImagingReason.Unsupported, freeform.Space)).Map(space => {
                uint first = (uint)_sites.Count;
                _sites.AddRange(freeform.Sites.Map(site => new vector_color_site {
                    start = Point(site.Start), end = Point(site.End.IfNone(site.Start)), color = Straight(site.Color), end_color = Straight(site.EndColor.IfNone(site.Color)), spread = site.Spread,
                }));
                return Placed(freeform, Matrix3x2.Identity, new vector_paint {
                    kind = vector_paint_kind.freeform, first = first, count = (uint)freeform.Sites.Count, mixing = space,
                });
            }),
            VectorPaint.Image image => Pictured(image),
            VectorPaint.Pattern => Fault.Of(ImagingReason.Unsupported, nameof(VectorPaint.Pattern)),
        };

    private uint Plain(VectorPaint paint, Unicolour color) => Added(_paints, new vector_paint { kind = vector_paint_kind.solid, tint = Straight(color) * Straight(paint.Tint) });

    private uint Pictured(VectorPaint.Image image) {
        _images[(uint)_paints.Count] = image.Picture;
        return Placed(image, Matrix3x2.Identity, new vector_paint { kind = vector_paint_kind.image, across = image.Across, down = image.Down });
    }

    [Description("Adds one row, a paint in its frame. A paint pressed flat takes a color where it has one, and is clear otherwise")]
    private uint Placed(VectorPaint paint, Matrix3x2 frame, vector_paint row, Option<Unicolour> flat = default)
        => Matrix3x2.Invert(frame * paint.Transform, out Matrix3x2 inverse) ? Added(_paints, row with { frame = inverse, tint = Straight(paint.Tint) })
            : flat.Map(color => Plain(paint, color)).IfNone(() => Added(_paints, new vector_paint()));

    private static Option<shading_color_mixing> Mixed(ColourSpace space)
        => space switch {
            ColourSpace.Oklab => shading_color_mixing.oklab,
            ColourSpace.Oklch => shading_color_mixing.oklch,
            ColourSpace.Rgb => shading_color_mixing.encoded,
            ColourSpace.RgbLinear => shading_color_mixing.linear,
            _ => None,
        };

    private Fin<uint> Ramped(VectorPaint.Gradient gradient) {
        ColorRamp ramp = gradient.Ramp;
        Seq<RampStop> authored = gradient.Midpoints.IsEmpty ? [] : ramp.Stops;
        (ColourSpace space, shading_color_mixing mixed) = (ramp is ColorRamp.Smooth smooth ? Mixed(smooth.Space).Map(found => (smooth.Space, found)) : None)
            .IfNone((ColourSpace.Oklab, shading_color_mixing.oklab));
        (Matrix3x2 frame, vector_paint paint) = gradient switch {
            VectorPaint.Linear line => (Framed(line.Start, line.End - line.Start), new vector_paint { kind = vector_paint_kind.linear }),
            VectorPaint.Radial disc => (Framed(disc.Center, disc.Radius), new vector_paint {
                kind = vector_paint_kind.radial, focal_point = Point((disc.FocalPoint.IfNone(disc.Center) - disc.Center) / disc.Radius), focal_radius = (float)(disc.FocalRadius / disc.Radius),
            }),
            VectorPaint.Conic turn => (Matrix3x2.CreateScale(1f, turn.Sweep.Radians < 0d ? -1f : 1f) * Framed(turn.Center, Complex.FromPolarCoordinates(1d, (double)turn.Start.Radians)),
                new vector_paint { kind = vector_paint_kind.conic, sweep = float.Clamp(float.Abs((float)turn.Sweep.Revolutions), float.ScaleB(1f, -20), 1f) }),
        };
        return ramp.Dense(space).Filter(static stops => !stops.IsEmpty).ToFin(Fault.Of(ImagingReason.NoSamples, ramp)).Map(stops => {
            uint first = (uint)_stops.Count;
            _stops.AddRange(Beyond(ramp.Under, Fraction.MinValue));
            _stops.AddRange(gradient.Midpoints.IsEmpty ? stops.Map(Stop) : stops.Zip(stops.Tail.Add(stops[^1]), PlacedStop));
            _stops.AddRange(Beyond(ramp.Over, Fraction.MaxValue));
            return Placed(gradient, frame, paint with {
                first = first,
                count = (uint)_stops.Count - first,
                across = gradient.Wrap,
                down = gradient.Wrap,
                smoothness = gradient.Smoothness,
                mixing = mixed,
            }, stops[^1].Color);
        });

        vector_stop Stop((Fraction At, Unicolour Color) stop) => new() { position = stop.At, color = Straight(stop.Color) };

        Seq<vector_stop> Beyond(Option<Unicolour> color, Fraction at) => color.Filter(_ => gradient.Wrap == WrapMode.Clamp).Map(held => Stop((at, held))).ToSeq();

        vector_stop PlacedStop((Fraction At, Unicolour Color) stop, (Fraction At, Unicolour Color) next)
            => (from span in authored.Zip(authored.Tail).Find(pair => pair.First.At <= stop.At && stop.At < pair.Second.At)
                from midpoint in gradient.Midpoints.Find(span.First.At).Filter(static share => share > Fraction.MinValue)
                let start = (double)span.First.At
                let length = span.Second.At - start
                let exponent = -double.Log2(midpoint)
                let low = double.Pow((stop.At - start) / length, exponent)
                let high = double.Pow((next.At - start) / length, exponent)
                let half = double.Pow((((double)stop.At + next.At) * 0.5d - start) / length, exponent)
                select Stop(stop) with {
                    position = stop.At == span.First.At ? stop.At : (float)(start + length * low),
                    midpoint = stop.At == span.First.At && next.At == span.Second.At ? midpoint : high > low ? (float)((half - low) / (high - low)) : 0f,
                }).IfNone(() => Stop(stop));

        static Matrix3x2 Framed(Complex origin, Complex axis)
            => new((float)axis.Real, (float)axis.Imaginary, -(float)axis.Imaginary, (float)axis.Real, (float)origin.Real, (float)origin.Imaginary);
    }
}
