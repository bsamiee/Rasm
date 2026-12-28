using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Traversals;

namespace Rasm.Metal.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Shape that shows at a place of a picture")]
public sealed record VectorHit(VectorDrawing.Shape Shape) {
    [Description("Its place among VectorDrawing.Shapes, from 1")] public required int Place { get; init; }
    [Description("Pixels to the edge of what shows of it, negative inside, and no farther than the reach asked for")] public required float Distance { get; init; }
    [Description("Unit direction out of it, 0 where its edge lies past the reach")] public required Vector2 Direction { get; init; }
}

[Description("A drawing traced on the GPU, to blend again and again into passes of the caller's own")]
public sealed unsafe class VectorPicture(MetalRenderer renderer) : IDisposable {
    [Description("A drawing the picture holds. Its digest is 0 until the whole view is traced. Blending shows one part of the view, and hits are asked of all of it")]
    private sealed record Trace(NativeResource Picture, DrawnVectors Source, DrawnShapes Shapes, UInt128 Digest, vector_view Whole, vector_view Shown);

    private static readonly ConditionalWeakTable<MetalRenderer, ConditionalWeakTable<DrawnVectors, VectorPicture>> s_drawn = [];

    private readonly Lock _using = new();
    private Option<Trace> _traced;
    private Seq<(Picture Paint, ColorEncoding Page, IMTLTexture Texture)> _paints;

    // --- [PICTURES]

    internal static Fin<Work> Lowered(DrawnVectors drawn)
        => VectorRows.Of(drawn).Map(rows => {
            using PinnedMemory pins = new();
            Seq<(Picture Paint, Picture Stored)> paints = rows.Paints;
            UInt128 digest = rows.Stated(pins, []).Digest;
            return (Work)new Work.Render(
                hash => hash.Appended((new XxHash128(), []), (nameof(VectorDrawing), digest, drawn.Reading, paints.Map(static row => row.Stored).Strict())),
                (scope, node) => {
                    return drawn.Reading is VectorReading.Shape
                        ? scope.Numbered(node, drawn.View.Extent, Drawn).Map(static texture => new Made(texture))
                        : scope.Produced(node, drawn.View.Extent, destination => Drawn(destination.Texture)).Map(static image => new Made(image));

                    IO<Unit> Drawn(IMTLTexture target)
                        => from textures in paints.MapM(row => scope.Texture(row.Stored).Map(texture => (row.Paint, Texture: texture)))
                           from written in IO.lift(() => s_drawn.GetOrCreateValue(scope.Renderer).GetValue(drawn, _ => new VectorPicture(scope.Renderer)).Written(scope.Stream, rows, textures, target))
                           select written;
                });
        });

    private Fin<Unit> Written(CommandStream stream, VectorRows rows, Seq<(Picture Paint, IMTLTexture Texture)> textures, IMTLTexture target) {
        vector_picture_role role = rows.Source.Reading switch {
            VectorReading.Ink => vector_picture_role.color,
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

    [Description("Traces the drawing for one view, and does nothing where both are as they were. Its colors blend in the encoding of the pass, sRGB where none is stated")]
    public IO<Unit> Prepare(VectorDrawing drawing, VectorView view, Option<ColorEncoding> encoding = default) {
        DrawnVectors drawn = new(drawing, view, VectorReading.Ink, encoding.IfNone(ColorEncoding.Srgb));
        return from blended in IO.lift(() => Fault.Unless(drawn.Page == drawn.Working, ImagingReason.Unsupported, drawn.Working))
               from traced in Textured(drawn, (rows, textures) => Traced(rows, textures, vector_picture_role.color, waits: true).Map(static _ => unit))
               select traced;
    }

    [Description("""
        Exchanges the drawing and traces the pixels of the view that look different, which it answers and the next blend draws alone, over the ground the caller lays there again.
        None where the view shows no change, and then nothing is left to blend. Preparing the drawing traces the whole view again
        """)]
    public IO<Option<Rectangle>> Redraw(VectorDrawing drawing)
        => from held in IO.lift(Held)
           from place in Textured(held.Source with { Drawing = drawing }, (rows, textures) => {
               using PinnedMemory pins = new();
               (vector_drawing next, vector_view whole, _) = rows.Stated(pins, textures);
               return from changed in Exchanged(rows, next, whole)
                      let part = NativeMethods.vector_view_changed(whole, changed.Change)
                      from shown in Place(part).Traverse(place => Prepared(changed.Trace.Picture, part, vector_picture_role.color).Map(_ => {
                          _traced = Some(changed.Trace with { Shown = part });
                          return place;
                      })).As()
                      select shown;
           })
           select place;

    private static Option<Rectangle> Place(vector_view part)
        => part.extent[0] is 0 ? None : Some(new Rectangle((int)part.place[0], (int)part.place[1], (int)part.extent[0], (int)part.extent[1]));

    private IO<T> Textured<T>(DrawnVectors drawn, Func<VectorRows, Seq<(Picture Paint, IMTLTexture Texture)>, Fin<T>> trace)
        => from rows in IO.lift(() => VectorRows.Of(drawn))
           from textures in rows.Paints.MapM(row => _paints.Find(held => ReferenceEquals(held.Paint, row.Paint) && held.Page == drawn.Page).Match(Some: IO.pure, None: () =>
               (from frame in renderer.Rendered(row.Stored)
                from lease in use(IO.lift(() => renderer.Textures.Leased(frame)))
                select (row.Paint, drawn.Page, Texture: lease.Detached())).Bracket()))
           from traced in IO.lift(() => {
               lock (_using)
                   return trace(rows, textures.Map(static row => (row.Paint, row.Texture))).Map(made => {
                       _paints = textures;
                       return made;
                   });
           })
           select traced;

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

    private static Fin<Unit> Prepared(NativeResource picture, vector_view view, vector_picture_role role) {
        vector_view* shown = &view;
        return picture.Retained(address => {
            vector_preparation preparation = new() { picture = (vector_picture*)address, views = shown, view_count = 1, wanted = 1u << (int)role };
            void* error = null;
            return NativeMethods.vector_picture_prepare(&preparation, 1, &error).Answered(error, nameof(VectorView));
        });
    }

    private Fin<(Trace Trace, vector_change Change)> Exchanged(VectorRows rows, vector_drawing drawing, vector_view view) {
        vector_drawing* stated = &drawing;
        vector_change change = default;
        vector_change* changed = &change;
        return _traced.Match(
            Some: held => held.Picture.Retained(address => {
                void* error = null;
                return NativeMethods.vector_picture_update((vector_picture*)address, stated, changed, &error).Answered(error, nameof(VectorDrawing));
            }).Map(_ => held.Picture),
            None: () => GraphicsSession.Of(renderer).Bind(session => session.Native.Retained(address => {
                vector_picture* picture = null;
                vector_picture** made = &picture;
                void* error = null;
                return NativeMethods.vector_picture_create((graphics_session*)address, stated, made, &error).Answered(error, nameof(VectorDrawing))
                    .Map(_ => new NativeResource((nint)(*made), static held => NativeMethods.vector_picture_destroy((vector_picture*)held)));
            }))).Map(picture => {
                Trace trace = new(picture, rows.Source, rows.Shapes, UInt128.Zero, view, view);
                _traced = Some(trace);
                return (trace, *changed);
            });
    }

    // --- [HITS]

    [Description("""
        Shapes that show at each of these pixels of the view, as a pointer gives them, from the topmost down and within their clips and masks. A fill and a stroke of one shape count once.
        A reach above 0 also finds what lies as many pixels beside a place
        """)]
    public IO<Seq<Seq<VectorHit>>> Hits(Seq<Vector2> places, int most = 1, float reach = 0f)
        => places.IsEmpty ? IO.pure(Seq<Seq<VectorHit>>())
            : (from held in IO.lift(Held)
               let rows = most * held.Shapes.Inks
               from points in use(IO.lift(() => renderer.Textures.Leased<Vector2>(places.ToArray())))
               from found in use(IO.lift(() => renderer.Textures.Leased((nuint)(places.Count * rows) * (nuint)sizeof(vector_hit), MTLResourceOptions.StorageModeShared | MTLResourceOptions.HazardTrackingModeTracked)))
               from shapes in IO.lift(() => {
                   lock (_using)
                       return from now in Held()
                              from whole in Prepared(now.Picture, now.Whole, vector_picture_role.color)
                              from asked in Asked(now.Picture, new vector_query { point_count = (uint)places.Count, hit_count = (uint)rows, reach = reach }, points.Buffer, found.Buffer)
                              select now.Shapes;
               })
               select Named(shapes, new ReadOnlySpan<vector_hit>((void*)found.Buffer.Contents, places.Count * rows), rows, most)).Bracket();

    private static Seq<Seq<VectorHit>> Named(DrawnShapes shapes, ReadOnlySpan<vector_hit> found, int rows, int most)
        => toSeq(found.ToArray().Chunk(rows)).Map(row => toSeq(row.TakeWhile(static hit => hit.copy != NativeMethods.vector_none)
            .Select(hit => (Drawn: shapes.Of(hit.node), Hit: hit)).GroupBy(static hit => hit.Drawn.Place).Select(static inks => inks.MinBy(static hit => hit.Hit.distance)).Take(most)
            .Select(static hit => new VectorHit(hit.Drawn.Shape) { Place = hit.Drawn.Place, Distance = hit.Hit.distance, Direction = hit.Hit.direction })).Strict()).Strict();

    private static Fin<Unit> Asked(NativeResource picture, vector_query query, IMTLBuffer points, IMTLBuffer hits) {
        vector_query* asked = &query;
        return picture.Retained(address => {
            void* error = null;
            return NativeMethods.vector_picture_query((vector_picture*)address, asked, (void*)(nint)points.Handle, (void*)(nint)hits.Handle, null, null, &error).Answered(error, nameof(VectorHit));
        });
    }

    // --- [BLENDING]

    [Description("Blends the drawing over the first color of an open pass. The pass keeps its pipeline, bindings, viewport, depth state and culling")]
    public Fin<Unit> Blend(IMTLRenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass) => Blend((INativeObject)encoder, commands, pass);

    [Description("Blends the drawing over the first color of an open pass of Metal 4. The pass keeps its pipeline, bindings, viewport, depth state and culling")]
    public Fin<Unit> Blend(IMTL4RenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass) => Blend((INativeObject)encoder, commands, pass);

    private Fin<Unit> Blend(INativeObject encoder, GpuCommands commands, PassAttachments pass) {
        scheduling_attachments attachments = new() { depth_format = (uint)pass.Depth, stencil_format = (uint)pass.Stencil, sample_count = (uint)pass.Samples };
        foreach ((int index, MTLPixelFormat format) in pass.Colors.Index())
            attachments.color_formats[index] = (uint)format;
        scheduling_attachments* stated = &attachments;
        lock (_using)
            return Held().Bind(held => Prepared(held.Picture, held.Shown, vector_picture_role.color).Bind(_ => held.Picture.Retained(address => {
                void* retained = null;
                void* error = null;
                scheduling_commands into = new() { current = (void*)(nint)encoder.Handle, attachments = stated };
                Fin<Unit> blended = NativeMethods.vector_picture_draw((vector_picture*)address, null, &into, &retained, &error).Answered(error, nameof(PassAttachments));
                ignore(Optional(Runtime.GetNSObject<NSObject>((nint)retained, owns: true)).Iter(owner => commands.Keep(owner)));
                return blended;
            })));
    }

    public void Dispose() {
        lock (_using) {
            ignore(_traced.Iter(static held => held.Picture.Dispose()));
            _traced = None;
        }
    }
}
