using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FieldChain(Seq<(field_kind Kind, int Place, ReadOnlyMemory<byte> Record)> Steps, Seq<TextureBinding> Pictures) {
    private const int Held = 0;
    private const int Own = 1;
    private const int Read = 2;

    private static readonly FieldChain s_empty = new([], []);

    internal Parameters Parameters {
        get {
            Seq<int> strides = Steps.Map(static step => Aligned(Unsafe.SizeOf<field_step>() + step.Record.Length)).Strict();
            int length = Unsafe.SizeOf<field_chain_header>() + strides.Sum();
            byte[] bytes = new byte[length + Pictures.Count * Unsafe.SizeOf<metal_table_texture>()];
            MemoryMarshal.Write(bytes, new field_chain_header { bytes = (uint)length, steps = (uint)Steps.Count, pictures = (uint)Pictures.Count });
            ignore(Steps.Zip(strides).Fold((Offset: Unsafe.SizeOf<field_chain_header>(), Left: Steps.Count), (held, row) => {
                (var step, int stride) = row;
                MemoryMarshal.Write(bytes.AsSpan(held.Offset), new field_step { stride = (uint)stride, type = (ushort)step.Kind, place = (byte)step.Place, result = (held.Left is 1).Flag });
                step.Record.Span.CopyTo(bytes.AsSpan(held.Offset + Unsafe.SizeOf<field_step>()));
                return (held.Offset + stride, held.Left - 1);
            }));
            return new(bytes, Pictures.Map((picture, index) => (length + index * Unsafe.SizeOf<metal_table_texture>(), picture)).Strict());

            static int Aligned(int size) => (size + (int)ShadingTypes.field_alignment - 1) / (int)ShadingTypes.field_alignment * (int)ShadingTypes.field_alignment;
        }
    }

    // --- [SELECTIONS]

    internal static FieldChain Selected(Picture input, Seq<(Option<Picture> Picture, imaging_key Key)> keys)
        => Product(s_empty, keys.Map(row => (Picture: Some((TextureBinding)row.Picture.IfNone(input)), row.Key)));

    internal static FieldChain Selected(Seq<imaging_key> keys) => Product(s_empty, keys.Map(static key => (Picture: Option<TextureBinding>.None, Key: key)));

    internal static FieldChain Masked(Picture.Masked masked)
        => masked.Masks.Fold(
            masked.Before.Match(
                Some: static before => s_empty.Picture(Held, Some((TextureBinding)before), field_sampling.nearest),
                None: () => s_empty.Then(field_kind.value, Held, new field_value { value = new Vector4(masked.Masks[0].Operation == MaskOperation.Add ? 0f : 1f) })),
            (chain, mask) => {
                FieldChain read = chain.Picture(Read, Some((TextureBinding)mask.Matte.IfNone(masked.Input)), field_sampling.linear);
                FieldChain keyed = mask.Key switch {
                    MaskKey.Alpha => read.Key(Own, new imaging_key { measure = imaging_measure.coverage, answer = imaging_key_answer.value }),
                    MaskKey.Lightness lightness => read.Key(Own, new imaging_key {
                        measure = imaging_measure.light, alpha = metal_pixel_alpha.opaque, light = Weights(lightness.Working), answer = imaging_key_answer.value,
                    }),
                    MaskKey.Luminance luminance => read.Key(Own, new imaging_key {
                        measure = imaging_measure.light, light = Weights(luminance.Working), low = luminance.Levels.Low, high = luminance.Levels.High,
                    }),
                    MaskKey.Clipping clipping => read
                        .Key(Own, new imaging_key { measure = imaging_measure.least, answer = imaging_key_answer.outside, low = clipping.Levels.Low, high = float.PositiveInfinity })
                        .Key(Read, new imaging_key { measure = imaging_measure.peak, answer = imaging_key_answer.outside, low = float.NegativeInfinity, high = float.BitDecrement(clipping.Levels.High) })
                        .Joined(Own, field_operation.greatest, Own, Read),
                };
                FieldChain own = mask.Inverted ? keyed.Joined(Own, field_operation.apart, Own, other: 1f) : keyed;
                return mask.Operation.Map(
                    add: own.Joined(Held, field_operation.greatest, Held, Own),
                    subtract: own.Joined(Held, field_operation.difference, Held, Own).Joined(Held, field_operation.greatest, Held),
                    multiply: own.Joined(Held, field_operation.product, Held, Own));
            });

    internal static Light_weights Weights(Gamut working) => new() { rgb = working.Luminance };

    private static FieldChain Product(FieldChain chain, Seq<(Option<TextureBinding> Picture, imaging_key Key)> keys)
        => keys.Fold((Chain: chain, First: true), static (held, row) => {
            FieldChain read = held.Chain.Picture(Read, row.Picture, field_sampling.nearest);
            return (held.First ? read.Key(Held, row.Key) : read.Key(Own, row.Key).Joined(Held, field_operation.product, Held, Own), false);
        }).Chain;

    // --- [STEPS]

    private FieldChain Then<T>(field_kind kind, int place, T record) where T : unmanaged
        => this with { Steps = Steps.Add((kind, place, MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in record)).ToArray())) };

    private FieldChain Picture(int place, Option<TextureBinding> picture, field_sampling sampling)
        => (this with { Pictures = Pictures + picture.ToSeq() }).Then(field_kind.picture, place, new field_picture {
            picture = new field_picture_slot { slot = picture.Match(Some: _ => (uint)Pictures.Count + 1u, None: static () => 0u) },
            across = metal_wrap_mode_code.clamp, down = metal_wrap_mode_code.clamp, sampling = sampling,
        });

    private FieldChain Key(int place, imaging_key key) => Then(field_kind.added, place, key with { source = Read + 1u });

    private FieldChain Joined(int place, field_operation operation, int first, Option<int> second = default, float other = 0f)
        => Then(field_kind.combination, place, new field_combination {
            operation = operation, first = (uint)first + 1u, second = second.Map(static held => (uint)held + 1u).IfNone(0u), other = new Vector4(other), share = 1f,
        });
}
