using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate ref TControl MaterialControl<TStage, TControl>(ref TStage stage) where TStage : unmanaged where TControl : unmanaged;

public readonly record struct MaterialVarying<TStage>(material_varying Control, Option<PixelFrame> Image) where TStage : unmanaged;

public sealed class MaterialSurface {
    public Type Stage { get; }
    public ImmutableArray<byte> Controls { get; }
    public Seq<(material_varying Control, Option<PixelFrame> Image)> Varying { get; }
    public Option<MaterialSurface> Before { get; }
    public Option<MaterialSurface> Second { get; }

    private MaterialSurface(
        Type stage, ImmutableArray<byte> controls, Seq<(material_varying Control, Option<PixelFrame> Image)> varying, Option<MaterialSurface> before, Option<MaterialSurface> second)
        => (Stage, Controls, Varying, Before, Second) = (stage, controls, varying, before, second);

    // --- [STAGES]

    public static MaterialSurface Of<TStage>(TStage controls, params ReadOnlySpan<MaterialVarying<TStage>> varying) where TStage : unmanaged
        => Formed(controls, varying, before: None, second: None);

    public MaterialSurface Then<TStage>(TStage controls, params ReadOnlySpan<MaterialVarying<TStage>> varying) where TStage : unmanaged
        => Formed(controls, varying, before: this, second: None);

    public MaterialSurface Joined<TStage>(MaterialSurface second, TStage controls, params ReadOnlySpan<MaterialVarying<TStage>> varying) where TStage : unmanaged
        => Formed(controls, varying, before: this, second);

    private static MaterialSurface Formed<TStage>(TStage controls, ReadOnlySpan<MaterialVarying<TStage>> varying, Option<MaterialSurface> before, Option<MaterialSurface> second)
        where TStage : unmanaged
        => new(typeof(TStage), [.. MemoryMarshal.AsBytes(new ReadOnlySpan<TStage>(in controls))], toSeq(varying.ToArray()).Map(static held => (held.Control, held.Image)).Strict(), before, second);

    // --- [CONTROLS]

    public static MaterialVarying<TStage> Vary<TStage, TControl>(
        MaterialControl<TStage, TControl> control, Vector4 least, Vector4 most, material_field by, Option<PixelFrame> image = default)
        where TStage : unmanaged where TControl : unmanaged {
        TStage stage = default;
        return new(new material_varying {
            offset = (uint)Unsafe.ByteOffset(ref Unsafe.As<TStage, byte>(ref stage), ref Unsafe.As<TControl, byte>(ref control(ref stage))),
            least = least,
            most = most,
            field = by,
        }, image);
    }

    // --- [ORDER]

    public Seq<MaterialSurface> Ordered => Following([]);

    private Seq<MaterialSurface> Following(Seq<MaterialSurface> formed)
        => formed.Exists(held => ReferenceEquals(held, this)) ? formed
            : Seq(Before, Second).Somes().Fold(formed, static (held, surface) => surface.Following(held)).Add(this);
}
