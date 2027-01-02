using System.Collections.Generic;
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
using Rasm.Metal.Textures;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using SuperLinq;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class VectorPicture(MetalRenderer renderer) : IDisposable {
    private sealed record Trace(NativeResource Picture, VectorView Source, IReadOnlyList<VectorDrawing.Shape> Shapes, IReadOnlyList<int> Owners) {
        public UInt128 Digest { get; init; }
        public required vector_view Whole { get; init; }
        public required vector_view Shown { get; init; }
        public Option<vector_change> Pending { get; init; }
        public Seq<(Picture Paint, Option<ColorEncoding> Page, TextureLease Lease)> Paints { get; init; }
    }

    private delegate scheduling_status PictureCall(vector_picture* picture, void** error);

    private static readonly ConditionalWeakTable<MetalRenderer, ConditionalWeakTable<VectorView, Lazy<VectorPicture>>> s_drawn = [];
    private static readonly vector_change s_unchanged = new() { bounds = new Vector4(float.PositiveInfinity, float.PositiveInfinity, float.NegativeInfinity, float.NegativeInfinity) };

    private readonly Lock _using = new();
    private Option<Trace> _traced;
    private (Option<Trace> Drawn, Task<Fin<Unit>> Ended) _writing = (None, Task.FromResult(Fin.Succ(unit)));

    public uint ViewCapacity { get; init; }

    // --- [PICTURES]

    internal static Fin<Work> Lowered(VectorView view)
        => VectorRows.Of(view).Map(rows => {
            Seq<(Picture Paint, Picture Stored)> paints = rows.Paints;
            UInt128 digest = rows.Stated(pins: null, []).Digest;
            return (Work)new Work.Render(
                hash => hash.Appended((new XxHash128(), []), (nameof(VectorDrawing), digest, view.Readings, paints.Map(static row => row.Stored).Strict())),
                (scope, node) => {
                    return view.Readings switch {
                        [VectorReading.Shape] => scope.Numbered(node, view.Extent, target => Drawn([target])).Map(static texture => new Made(texture)),
                        [_] => scope.Produced(node, view.Extent, target => Drawn([target.Texture])).Map(static image => new Made(image)),
                        var readings => from planes in readings.MapM(reading => IO.lift(() => scope.Renderer.Textures.Leased(new TextureShape(view.Extent,
                                reading is VectorReading.Shape ? MTLPixelFormat.R32Uint : MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite)).Map(scope.Stream.Resources.Hold)))
                                        from drawn in Drawn(planes.Map(static plane => plane.Texture).Strict())
                                        select new Made(planes.Map(static plane => new RunOutput(plane)).Strict()),
                    };

                    IO<Unit> Drawn(Seq<IMTLTexture> targets)
                        => paints.MapM(row => scope.Texture(row.Stored).Map(texture => (row.Paint, Texture: texture))).Bind(textures => IO.lift(() =>
                            s_drawn.GetOrCreateValue(scope.Renderer).GetOrAdd(view, static (_, renderer) => new(() => new VectorPicture(renderer)), scope.Renderer)
                                .Value.Written(scope.Stream, rows, textures, targets)));
                }, CacheOutput: view.Readings.Count is 1);
        });

    private static vector_picture_role Primary(VectorView view) => view.InkCount is 0 ? vector_picture_role.color : vector_picture_role.inks;

    private static uint Wanted(vector_picture_role role) => 1u << (int)role;

    private Fin<Unit> Written(CommandStream stream, VectorRows rows, Seq<(Picture Paint, IMTLTexture Texture)> textures, Seq<IMTLTexture> targets) {
        vector_results results = default;
        vector_results* written = &results;
        uint wanted = rows.Source.Readings.Zip(targets).Fold(0u, (mask, pair) => {
            vector_picture_role role = Role(pair.First);
            ((void**)written)[(uint)role] = (void*)(nint)pair.Second.Handle;
            return mask | Wanted(role);
        });
        lock (_using) {
            Fin<Unit> drawn = Traced(rows, textures, wanted, waits: stream.Purpose is not CommandPurpose.Lent).Bind(trace => trace.Picture.Retained(address =>
                GraphicsSession.Written(stream, nameof(VectorDrawing), (commands, retained, error) => NativeMethods.vector_picture_draw((vector_picture*)address, written, commands, retained, error))));
            GC.KeepAlive(targets);
            return drawn;
        }

        vector_picture_role Role(VectorReading reading) => reading switch {
            VectorReading.Ink => Primary(rows.Source),
            VectorReading.LaterInks => vector_picture_role.later_inks,
            VectorReading.Coverage => vector_picture_role.coverage,
            VectorReading.Distance => vector_picture_role.distance,
            VectorReading.MultichannelDistance => vector_picture_role.multichannel_distance,
            VectorReading.Stroke => vector_picture_role.stroke,
            VectorReading.Shape => vector_picture_role.identity,
        };
    }

    // --- [TRACING]

    public IO<Option<Rectangle>> Prepare(VectorView view, bool partly = false)
        => (from blended in IO.lift(Fault.Unless(view.InkCount > 0 || view.Page == view.Encoding, ImagingReason.Unsupported, view.Encoding))
            from rows in IO.lift(() => VectorRows.Of(view))
            let page = view.InkCount is 0 ? Some(view.Page) : Option<ColorEncoding>.None
            from paints in rows.Paints.MapM(row => use(Painted(row, page)).Map(lease => (row.Paint, Page: page, Lease: lease)))
            let textures = paints.Map(static row => (row.Paint, Texture: row.Lease.Detached())).Strict()
            from shown in IO.lift(() => {
                lock (_using)
                    return Traced(rows, textures, Wanted(Primary(rows.Source)), waits: true, partly, paints).Map(static trace => Place(trace.Shown));
            })
            select shown).BracketFail();

    private IO<TextureLease> Painted((Picture Paint, Picture Stored) row, Option<ColorEncoding> page)
        => IO.lift(() => {
            lock (_using)
                return _traced.Bind(trace => trace.Paints.Find(held => ReferenceEquals(held.Paint, row.Paint) && held.Page == page)).Bind(static held => held.Lease.Retain());
        }).Bind(found => found.Match(Some: IO.pure, None: () => renderer.Rendered(row.Stored).Bind(frame => IO.lift(() => renderer.Textures.Leased(frame)))));

    private Fin<Trace> Traced(VectorRows rows, Seq<(Picture Paint, IMTLTexture Texture)> textures, uint wanted, bool waits, bool partly = false,
        Seq<(Picture Paint, Option<ColorEncoding> Page, TextureLease Lease)> paints = default) {
        using PinnedMemory pins = new();
        (vector_drawing drawing, vector_view whole, UInt128 digest) = rows.Stated(pins, textures);
        Fin<Trace> result = _traced.Filter(held => !partly && held.Digest == digest).Map(held =>
            (Place(held.Shown) == Place(held.Whole) ? unit : Prepared(held.Picture, held.Whole, wanted))
                .Map(_ => Current(held.Picture, whole, None))).IfNone(() =>
            from allowed in Fault.Unless(waits, MetalReason.Unsupported, nameof(VectorDrawing))
            from exchanged in Exchanged(drawing)
            let pending = _traced.Filter(held => partly && held.Source with { Drawing = rows.Source.Drawing } == rows.Source).Bind(Unwritten).Map(before => Joined(before, exchanged.Change))
            let shown = pending.Map(change => NativeMethods.vector_view_changed(whole, change)).IfNone(whole)
            from prepared in Place(shown).Traverse(_ => Prepared(exchanged.Picture, shown, wanted)).As().MapFail(error => {
                exchanged.Picture.Dispose();
                return Published(None).Return(error);
            })
            select Current(exchanged.Picture, shown, pending));
        GC.KeepAlive(textures);
        return result.Map(trace => Published(Some(trace)).Return(trace));

        Trace Current(NativeResource picture, vector_view shown, Option<vector_change> pending)
            => new(picture, rows.Source, rows.Shapes, rows.Owners) { Digest = digest, Whole = whole, Shown = shown, Pending = pending, Paints = paints };

        Option<vector_change> Unwritten(Trace held)
            => _writing.Drawn.Exists(drawn => ReferenceEquals(drawn, held)) && _writing.Ended is { IsCompletedSuccessfully: true, Result.IsSucc: true } ? Some(s_unchanged) : held.Pending;

        static vector_change Joined(vector_change before, vector_change after)
            => new() {
                bounds = new Vector4(Vector2.Min(before.bounds.AsVector2(), after.bounds.AsVector2()),
                    float.Max(before.bounds.Z, after.bounds.Z), float.Max(before.bounds.W, after.bounds.W)),
                margin = float.Max(before.margin, after.margin), viewport_margin = float.Max(before.viewport_margin, after.viewport_margin),
            };
    }

    private Unit Published(Option<Trace> next) {
        Option<Trace> prior = _traced;
        _traced = next;
        return prior.Iter(static held => held.Paints.Iter(static row => row.Lease.Dispose()));
    }

    private static Option<Rectangle> Place(vector_view part)
        => part.extent[0] is 0 ? None : Some(new Rectangle((int)part.place[0], (int)part.place[1], (int)part.extent[0], (int)part.extent[1]));

    private Fin<Trace> Held() => _traced.ToFin(Fault.Of(MetalReason.Missing, nameof(Prepare)));

    private Fin<Unit> Prepared(NativeResource picture, vector_view view, uint wanted) {
        vector_view* shown = &view;
        return Called(picture, nameof(VectorView), (address, error) => {
            vector_preparation preparation = new() { picture = address, views = shown, view_count = 1, capacity = ViewCapacity, wanted = wanted };
            return NativeMethods.vector_picture_prepare(&preparation, 1, error);
        });
    }

    private static Fin<Unit> Called(NativeResource picture, object subject, PictureCall call)
        => picture.Retained(address => {
            void* error = null;
            scheduling_status status = call((vector_picture*)address, &error);
            GC.KeepAlive(call);
            return status.Answered(error, subject);
        });

    private Fin<(NativeResource Picture, vector_change Change)> Exchanged(vector_drawing drawing) {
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
            }))).Map(picture => (picture, *changed));
    }

    // --- [HITS]

    public IO<Seq<Seq<(VectorDrawing.Shape Shape, int Place, float Distance, Vector2 Direction)>>> Hits(Seq<Vector2> places, int most = 1, float reach = 0f)
        => places.IsEmpty ? IO.pure(Seq<Seq<(VectorDrawing.Shape Shape, int Place, float Distance, Vector2 Direction)>>())
            : IO.lift(environment => {
                lock (_using)
                    return (from held in IO.lift(Held)
                            let rows = (long)most * held.Shapes.Aggregate(1, static (inks, shape) => int.Max(inks, shape.Inks.Count))
                            from sized in IO.lift(Fault.Unless(places.Count <= NativeMethods.vector_item_limit && rows is > 0 and <= NativeMethods.vector_hit_limit
                                && rows <= int.MaxValue / places.Count, MetalReason.Oversize, (places.Count, rows)))
                            from nearby in IO.lift(Fault.Unless(reach is >= 0f and <= NativeMethods.vector_reach_limit, MetalReason.Invalid, reach))
                            from points in use(IO.lift(() => renderer.Textures.Leased(places.AsSpan())))
                            from found in use(IO.lift(() => renderer.Textures.Leased((nuint)places.Count * (nuint)rows * (nuint)sizeof(vector_hit), MTLResourceOptions.HazardTrackingModeTracked)))
                            from prepared in IO.lift(() => Prepared(held.Picture, held.Whole, Wanted(Primary(held.Source))))
                            from asked in IO.lift(() => Asked(held.Picture, new vector_query { point_count = (uint)places.Count, hit_count = (uint)rows, reach = reach }, points.Buffer, found.Buffer))
                            select Named(held, found.Buffer, places.Count, (int)rows, most)).Bracket().RunSafe(environment);
            });

    private static Seq<Seq<(VectorDrawing.Shape Shape, int Place, float Distance, Vector2 Direction)>> Named(Trace trace, IMTLBuffer found, int count, int rows, int most) {
        vector_hit* hits = (vector_hit*)found.Contents;
        return toSeq(Range(0, count)).Map(index => toSeq(Enumerable.Range(0, rows).Select(at => hits[index * rows + at]).TakeWhile(static hit => hit.copy != NativeMethods.vector_none)
            .GroupBy(hit => trace.Owners[(int)hit.node]).Select(static inks => (Place: inks.Key, Hit: inks.MinBy(static hit => hit.distance))).Take(most)
            .Select(hit => (Shape: trace.Shapes[hit.Place - 1], hit.Place, Distance: hit.Hit.distance, Direction: hit.Hit.direction))).Strict()).Strict();
    }

    private static Fin<Unit> Asked(NativeResource picture, vector_query query, IMTLBuffer points, IMTLBuffer hits) {
        vector_query* asked = &query;
        return Called(picture, nameof(Hits), (address, error) => NativeMethods.vector_picture_query(address, asked, (void*)(nint)points.Handle, (void*)(nint)hits.Handle, commands: null, retained: null, error));
    }

    // --- [BLENDING]

    public Fin<Unit> Blend(IMTLRenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass) => Blend((INativeObject)encoder, commands, pass);
    public Fin<Unit> Blend(IMTL4RenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass) => Blend((INativeObject)encoder, commands, pass);

    private Fin<Unit> Blend(INativeObject encoder, GpuCommands commands, PassAttachments pass) {
        scheduling_attachments attachments = new() { depth_format = (uint)pass.Depth, stencil_format = (uint)pass.Stencil, sample_count = (uint)pass.Samples };
        foreach ((int index, MTLPixelFormat format) in pass.Colors.Take(PaceTypes.scheduling_color_limit).AsEnumerable().Index())
            attachments.color_formats[index] = (uint)format;
        scheduling_attachments* stated = &attachments;
        lock (_using)
            return from held in Held()
                   from drawn in Place(held.Shown).Traverse(_ =>
                       from idle in Fault.Unless(_writing.Ended.IsCompleted, MetalReason.Interrupted, nameof(Blend))
                       from prepared in Prepared(held.Picture, held.Shown, Wanted(vector_picture_role.color))
                       from written in Called(held.Picture, nameof(PassAttachments), Drawn).Map(_ => {
                           _traced = Some(held with { Pending = None });
                           _writing = (_traced, commands.EndAsync());
                           return unit;
                       })
                       select written).As()
                   select unit;

        scheduling_status Drawn(vector_picture* picture, void** error) {
            void* retained = null;
            scheduling_commands into = new() { current = (void*)(nint)encoder.Handle, attachments = stated };
            scheduling_status status = NativeMethods.vector_picture_draw(picture, results: null, &into, &retained, error);
            ignore(Optional(Runtime.GetNSObject<NSObject>((nint)retained, owns: true)).Iter(owner => commands.Keep(owner)));
            return status;
        }
    }

    // --- [CLEANUP]

    public void Dispose() {
        lock (_using) {
            ignore(_traced.Iter(static held => held.Picture.Dispose()));
            ignore(Published(None));
        }
    }
}

internal sealed class VectorRows {
    private readonly record struct Space(UnitsNet.Length Unit, double Scale) {
        internal Space Within(Matrix3x2 placement, UnitsNet.Length unit) => new(unit, Scale * double.Sqrt(double.Abs(placement.GetDeterminant())));
    }

    private const int LevelSteps = 1 << 8;

    private static readonly vector_node s_plain = new() { transform = Matrix3x2.Identity, opacity = 1f };
    private static readonly vector_group s_open = new() { clip = NativeMethods.vector_none, mask_backdrop = Vector4.UnitW };
    private static readonly VectorPaint s_solid = Css.Black;

    private readonly ColorEncoding _page;
    private readonly bool _numbered;
    private readonly Func<Vector4, Vector4> _encode;
    private readonly Dictionary<VectorPath, uint> _outlined = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<Picture, List<int>> _images = [with(ReferenceEqualityComparer.Instance)];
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
    internal List<VectorDrawing.Shape> Shapes { get; } = [];
    internal List<int> Owners { get; } = [];

    private VectorRows(VectorView source) {
        (Source, _page, _encode) = (source, source.Page, ColorEncoding.Linear(source.Page.Gamut).Transform(source.Page));
        _numbered = source.Readings.Exists(static reading => reading is VectorReading.Shape) && !source.Readings.Exists(static reading => reading is VectorReading.Ink or VectorReading.LaterInks);
        _outlines = new(() => VectorDrawing.Outlines(toSeq(_paths)));
    }

    private Vector2 Viewport => Source.Viewport.IfNone(Source.Extent).Point(Vector2.One);

    internal Seq<(Picture Paint, Picture Stored)> Paints
        => toSeq(_images.Keys)
            .Map(paint => (paint, Source.InkCount is 0 ? paint.Converted(paint.Content.Encoding.IfNone(Source.Encoding), _page) : paint)).Strict();

    internal static Fin<VectorRows> Of(VectorView source) {
        VectorRows rows = new(source);
        return from placed in Fault.Unless(source.Corner is { X: >= 0, Y: >= 0 }, ImagingReason.Range, source.Corner)
               from divided in Fault.Unless(source.Regions >= 2u, ImagingReason.Range, source.Regions)
               from drawn in rows.Drawn(source.Drawing, new Space(VectorDrawing.UserUnit, 1d))
               select rows;
    }

    internal unsafe (vector_drawing Drawing, vector_view View, UInt128 Digest) Stated(PinnedMemory? pins, Seq<(Picture Paint, IMTLTexture Texture)> textures) {
        Matrix4x4 placement = Source.Placement;
        vector_view view = new() {
            transform = new packed_float3x3 {
                c0 = new Vector3(placement.M11, placement.M12, placement.M14), c1 = new Vector3(placement.M21, placement.M22, placement.M24),
                c2 = new Vector3(placement.M41, placement.M42, placement.M44),
            },
            viewport = Viewport, flatness = Source.Flatness, dither = Source.Dither, strokes = Source.Readings.Exists(static reading => reading is VectorReading.Stroke).Flag,
            regions = Source.Regions, background = Source.Background.Map(Straight).IfNone(Vector4.Zero),
            spread = Source.Readings.Exists(static reading => reading is VectorReading.Distance or VectorReading.MultichannelDistance or VectorReading.Stroke) ? Source.Reach : 0f,
        };
        (view.origin[0], view.origin[1]) = ((uint)Source.Corner.X, (uint)Source.Corner.Y);
        (view.extent[0], view.extent[1]) = ((uint)Source.Extent.Width, (uint)Source.Extent.Height);
        shading_color_encoding encoding = _page.Stored;
        XxHash128 digest = new XxHash128().Bytes(MemoryMarshal.AsBytes(new ReadOnlySpan<vector_view>(in view))).Integer((uint)encoding.primaries).Integer((uint)encoding.transfer)
            .Integer(Source.InkCount).Integer((uint)Source.Process);
        vector_paint[] paints = textures.IsEmpty ? [] : [.. _paints];
        textures.Iter(row => {
            ulong handle = row.Texture.GpuResourceId.Impl;
            _images[row.Paint].ForEach(index => paints[index].image.handle = handle);
        });
        vector_drawing drawing = new() {
            paths = _outlines.Value.Pinned(pins, digest),
            nodes = Held(_nodes), node_count = (nuint)_nodes.Count, shapes = Held(_shapes), shape_count = (nuint)_shapes.Count,
            groups = Held(_groups), group_count = (nuint)_groups.Count, instances = Held(_instances), instances_count = (nuint)_instances.Count,
            placements = Held(_placements), placement_count = (nuint)_placements.Count, strokes = Held(_strokes), stroke_count = (nuint)_strokes.Count,
            dashes = Held(_dashes), dash_count = (nuint)_dashes.Count, stations = Held(_stations), station_count = (nuint)_stations.Count,
            paints = textures.IsEmpty ? Held(_paints) : paints.Pinned(pins, digest), paint_count = (nuint)_paints.Count,
            stops = Held(_stops), stop_count = (nuint)_stops.Count, mesh_points = Held(_meshPoints), mesh_point_count = (nuint)_meshPoints.Count,
            sites = Held(_sites), site_count = (nuint)_sites.Count,
            levels = Held(_levels), level_count = (nuint)_levels.Count, images = (void**)textures.Map(static row => (nint)row.Texture.Handle).ToArray().Pinned(pins, digest), image_count = (nuint)textures.Count,
            encoding = encoding, inks = (uint)Source.InkCount, process = Source.Process,
        };
        return (drawing, view, digest.GetCurrentHashAsUInt128());

        T* Held<T>(List<T> rows) where T : unmanaged {
            ignore(digest.Bytes(MemoryMarshal.AsBytes(CollectionsMarshal.AsSpan(rows))));
            return pins is null ? null : pins.Of<T>(rows.ToArray());
        }
    }

    private static uint Added<T>(List<T> rows, T row) {
        rows.Add(row);
        return (uint)rows.Count - 1u;
    }

    private static Vector2 Point(Complex at) => new((float)at.Real, (float)at.Imaginary);
    private static Fin<Unit> Each<T>(Seq<T> items, Func<T, Fin<Unit>> step) => items.FoldM(unit, (_, item) => step(item)).As();

    // --- [NODES]

    private uint Noded(vector_node node) {
        Owners.Add(Shapes.Count);
        return Added(_nodes, node);
    }

    private Fin<Unit> Drawn(VectorDrawing drawing, Space around, bool within = false) {
        (Matrix3x2 placement, UnitsNet.Length one) = drawing.Placed(around.Unit);
        Space inside = around.Within(placement, one);
        vector_node node = new() { transform = placement, opacity = drawing.Opacity, blend_mode = drawing.Blend.Mode, id = (uint)_nodes.Count + 1u };
        return drawing switch {
            VectorDrawing.Shape shape => Inks(shape),
            VectorDrawing.Group group => Grouped(node, s_open with {
                isolated = (ushort)group.Isolated.Flag,
                knockout = group.Knockout,
                opacity_is_shape = (ushort)group.OpacityIsShape.Flag,
            }, group.Mask, inside, () => Each(group.Drawings, inner => Drawn(inner, inside, within))),
        };

        Fin<Unit> Inks(VectorDrawing.Shape shape) {
            Shapes.AddRange(within ? [] : [shape]);
            node.id = shape.Number.IfNone(within ? node.id : (uint)Shapes.Count);
            bool alone = shape.Inks.Count is 1 || (shape.Opacity == Fraction.MaxValue && shape.Blend == BlendingMode.Normal);
            return shape.Mask.IsNone && alone ? Laid(node) : Grouped(node, s_open with { isolated = 1 }, shape.Mask, inside, () => Laid(s_plain with { id = node.id }));

            Fin<Unit> Laid(vector_node bare)
                => Each(shape.Inks, ink => within || !_numbered ? Inked(bare, shape, ink, inside) : ink switch {
                    VectorPaint => Inked(bare, shape, s_solid, inside),
                    VectorStroke stroke => Inked(bare with { id = shape.Number.IfNone(0u) }, shape, stroke with { Paint = s_solid }, inside),
                });
        }
    }

    private Fin<Unit> Grouped(vector_node node, vector_group unmasked, Option<VectorMask> mask, Space inside, Func<Fin<Unit>> content) {
        int row = (int)Added(_groups, unmasked);
        return Enclosed(node with { kind = vector_node_kind.group, item = (uint)row }, first =>
            from masked in mask.Traverse(held => held.Drawing is VectorDrawing.Shape clip && held == VectorMask.Clip(clip.Path, clip.Rule)
                ? unmasked with { clip = Outlined(clip.Path), clip_rule = clip.Rule }
                : from keyed in Keyed(unmasked, held)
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
            mask_source = mask.Luminosity ? vector_mask_source.luminosity : held.Source,
            mask_backdrop = Straight(mask.Backdrop),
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
            VectorPaint paint => Shaped(node, new vector_shape { stroke = NativeMethods.vector_none, fill_rule = shape.Rule, paint_space = shape.PaintSpace }, shape.Path, paint),
            VectorStroke { Paint: VectorPaint.Pattern pattern } stroke => Repeated(node, s_open with { clip = Outlined(Around(shape.Path, Reach(stroke, inside))) },
                new VectorMask(new VectorDrawing.Shape(shape.Path, stroke with { Paint = Css.White })), pattern, inside),
            VectorStroke stroke => Shaped(node, new vector_shape { stroke = Stroked(stroke, inside), paint_space = shape.PaintSpace }, shape.Path, stroke.Paint),
        };

    private Fin<Unit> Shaped(vector_node node, vector_shape shape, VectorPath path, VectorPaint paint)
        => from first in Painted(paint)
           from later in Each(toSeq(Range(0, (Source.InkCount - 1) / 3)), index => Painted(paint.LaterInks.At(index)
               .IfNone(() => paint with { Tint = Css.Black.WithAlpha(paint.Tint.Alpha.A) })).Map(static _ => unit))
           let placed = shape with { path = Outlined(path), paint = first, overprint = paint.Overprint }
           select ignore(Noded(node with { kind = vector_node_kind.shape, item = Added(_shapes, placed) }));

    private Fin<Unit> Repeated(vector_node node, vector_group group, Option<VectorMask> mask, VectorPaint.Pattern pattern, Space inside)
        => Grouped(node, group with { isolated = 1 }, mask, inside, () => {
            uint placed = (uint)_placements.Count;
            Vector4 tint = Straight(pattern.Tint);
            _placements.AddRange(pattern.Placements.IsEmpty ? [new vector_placement { transform = Matrix3x2.Identity, tint = tint }]
                : pattern.Placements.Map(copy => new vector_placement { transform = copy.Transform, tint = tint * Straight(copy.Tint) }));
            uint item = Added(_instances, new vector_instances {
                first_placement = placed, placement_count = (uint)_placements.Count - placed, step = pattern.Step, step_count = pattern.Copies,
                column = Point(pattern.Across), row = Point(pattern.Down), row_shift = pattern.RowShift,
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

    internal static float Margin(VectorStroke stroke, PixelExtent extent, UnitsNet.Length unit, UnitsNet.Length pixel)
        => Margin(stroke, unit, length => (float)(length / pixel).ToDouble(), extent.Point(Vector2.One))
           * (stroke.Unit is VectorUnit.Drawing ? (float)(VectorDrawing.UserUnit / unit).ToDouble() : 1f);

    private static unsafe float Margin(VectorStroke stroke, UnitsNet.Length unit, Func<UnitsNet.Length, float> pixels, Vector2 viewport) {
        (vector_stroke pen, _, vector_station[] stations) = Measured(stroke, unit, pixels);
        fixed (vector_station* rows = stations)
            pen.excursion = NativeMethods.vector_stroke_excursion(pen.width, rows, (nuint)stations.Length);
        return NativeMethods.vector_stroke_margin(pen, viewport);
    }

    private double Reach(VectorStroke stroke, Space inside) {
        double scale = stroke.Unit switch {
            VectorUnit.User => 1d,
            VectorUnit.Drawing => inside.Scale,
            _ => inside.Scale * Source.Scale * Pixels(VectorDrawing.UserUnit),
        };
        return Margin(stroke, inside.Unit, Pixels, Viewport) / scale;
    }

    private uint Stroked(VectorStroke stroke, Space inside) {
        (vector_stroke pen, float[] dashes, vector_station[] stations) = Measured(stroke, inside.Unit, Pixels);
        (pen.first_dash, pen.first_station) = ((uint)_dashes.Count, (uint)_stations.Count);
        _dashes.AddRange(dashes);
        _stations.AddRange(stations);
        return Added(_strokes, pen);
    }

    private static (vector_stroke Pen, float[] Dashes, vector_station[] Stations) Measured(VectorStroke stroke, UnitsNet.Length unit, Func<UnitsNet.Length, float> pixels) {
        Func<UnitsNet.Length, float> length = stroke.Unit switch {
            VectorUnit.User => drawn => (float)(drawn / unit).ToDouble(),
            VectorUnit.Drawing => static drawn => (float)(drawn / VectorDrawing.UserUnit).ToDouble(),
            VectorUnit.Pixels => pixels,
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
        (CollectionsMarshal.GetValueRefOrAddDefault(_images, image.Picture, out _) ??= []).Add(_paints.Count);
        return Placed(image, Matrix3x2.Identity, new vector_paint { kind = vector_paint_kind.image, across = image.Across, down = image.Down });
    }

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
            _stops.AddRange(gradient.Midpoints.IsEmpty ? stops.Map(Stop) : stops.Lead(1, stops[^1], PlacedStop));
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

        Seq<vector_stop> Beyond(Option<Unicolour> color, Fraction at) => color.Filter(_ => gradient.Wrap is WrapMode.Clamp).Map(held => Stop((at, held))).ToSeq();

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
