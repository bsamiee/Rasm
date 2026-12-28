using System.ComponentModel;
using System.IO.Hashing;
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

[Description("A drawing traced on the GPU, to blend again and again into passes of the caller's own")]
public sealed unsafe class VectorPicture(MetalRenderer renderer) : IDisposable {
    private static readonly ConditionalWeakTable<MetalRenderer, ConditionalWeakTable<DrawnVectors, VectorPicture>> s_drawn = [];

    private readonly Lock _using = new();
    private Option<(NativeResource Picture, UInt128 Digest)> _traced;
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
            return Traced(rows, textures, role, waits: stream.Purpose is not CommandPurpose.Lent).Bind(picture => picture.Retained(address =>
                GraphicsSession.Written(stream, nameof(VectorDrawing), (commands, retained, error) => NativeMethods.vector_picture_draw((vector_picture*)address, written, commands, retained, error))));
    }

    // --- [TRACING]

    [Description("Traces the drawing for one view, and does nothing where both are as they were. Its colors blend in the encoding of the pass, sRGB where none is stated")]
    public IO<Unit> Prepare(VectorDrawing drawing, VectorView view, Option<ColorEncoding> encoding = default) {
        DrawnVectors drawn = new(drawing, view, VectorReading.Ink, encoding.IfNone(ColorEncoding.Srgb));
        return from blended in IO.lift(() => Fault.Unless(drawn.Page == drawn.Working, ImagingReason.Unsupported, drawn.Working))
               from rows in IO.lift(() => VectorRows.Of(drawn))
               from textures in rows.Paints.MapM(row => _paints.Find(held => ReferenceEquals(held.Paint, row.Paint) && held.Page == drawn.Page).Match(Some: IO.pure, None: () =>
                   (from frame in renderer.Rendered(row.Stored)
                    from lease in use(IO.lift(() => renderer.Textures.Leased(frame)))
                    select (row.Paint, drawn.Page, Texture: lease.Detached())).Bracket()))
               from traced in IO.lift(() => {
                   lock (_using)
                       return Traced(rows, textures.Map(static row => (row.Paint, row.Texture)), vector_picture_role.color, waits: true).Map(_ => ignore(_paints = textures));
               })
               select traced;
    }

    private Fin<NativeResource> Traced(VectorRows rows, Seq<(Picture Paint, IMTLTexture Texture)> textures, vector_picture_role role, bool waits) {
        using PinnedMemory pins = new();
        (vector_drawing drawing, vector_view view, UInt128 digest) = rows.Stated(pins, textures);
        vector_drawing* stated = &drawing;
        vector_view* shown = &view;
        return _traced.Filter(held => held.Digest == digest).Map(static held => Fin.Succ(held.Picture)).IfNone(() =>
            from allowed in Fault.Unless(waits, MetalReason.Unsupported, nameof(VectorDrawing))
            from picture in Stated(stated)
            let untraced = ignore(_traced = Some((picture, UInt128.Zero)))
            from prepared in picture.Retained(address => {
                vector_preparation preparation = new() { picture = (vector_picture*)address, views = shown, view_count = 1, wanted = 1u << (int)role };
                void* error = null;
                return NativeMethods.vector_picture_prepare(&preparation, 1, &error).Answered(error, nameof(VectorView));
            })
            let traced = ignore(_traced = Some((picture, digest)))
            select picture);
    }

    private Fin<NativeResource> Stated(vector_drawing* drawing)
        => _traced.Match(
            Some: held => held.Picture.Retained(address => {
                void* error = null;
                return NativeMethods.vector_picture_update((vector_picture*)address, drawing, null, &error).Answered(error, nameof(VectorDrawing));
            }).Map(_ => held.Picture),
            None: () => GraphicsSession.Of(renderer).Bind(session => session.Native.Retained(address => {
                vector_picture* picture = null;
                vector_picture** made = &picture;
                void* error = null;
                return NativeMethods.vector_picture_create((graphics_session*)address, drawing, made, &error).Answered(error, nameof(VectorDrawing))
                    .Map(_ => new NativeResource((nint)(*made), static held => NativeMethods.vector_picture_destroy((vector_picture*)held)));
            })));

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
            return _traced.ToFin(Fault.Of(MetalReason.Missing, nameof(Prepare))).Bind(held => held.Picture.Retained(address => {
                void* retained = null;
                void* error = null;
                scheduling_commands into = new() { current = (void*)(nint)encoder.Handle, attachments = stated };
                Fin<Unit> blended = NativeMethods.vector_picture_draw((vector_picture*)address, null, &into, &retained, &error).Answered(error, nameof(PassAttachments));
                ignore(Optional(Runtime.GetNSObject<NSObject>((nint)retained, owns: true)).Iter(owner => commands.Keep(owner)));
                return blended;
            }));
    }

    public void Dispose() {
        lock (_using) {
            ignore(_traced.Iter(static held => held.Picture.Dispose()));
            _traced = None;
        }
    }
}
