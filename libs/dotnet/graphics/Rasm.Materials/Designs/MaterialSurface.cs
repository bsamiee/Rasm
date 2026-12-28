using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Designs;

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
        => Staged(controls, varying, before: None, second: None);

    public MaterialSurface Then<TStage>(TStage controls, params ReadOnlySpan<MaterialVarying<TStage>> varying) where TStage : unmanaged
        => Staged(controls, varying, before: this, second: None);

    public MaterialSurface Joined<TStage>(MaterialSurface second, TStage controls, params ReadOnlySpan<MaterialVarying<TStage>> varying) where TStage : unmanaged
        => Staged(controls, varying, before: this, second);

    private static MaterialSurface Staged<TStage>(TStage controls, ReadOnlySpan<MaterialVarying<TStage>> varying, Option<MaterialSurface> before, Option<MaterialSurface> second)
        where TStage : unmanaged
        => new(typeof(TStage), [.. MemoryMarshal.AsBytes(new ReadOnlySpan<TStage>(in controls))], toSeq(varying.ToArray()).Map(static held => (held.Control, held.Image)).Strict(), before, second);

    // --- [CONTROLS]

    public static MaterialVarying<TStage> Vary<TStage, TControl>(
        MaterialControl<TStage, TControl> control, TControl least, TControl most, Option<PixelFrame> image = default, material_field by = default)
        where TStage : unmanaged where TControl : unmanaged {
        TStage stage = default;
        material_scalar scalar = Type.GetTypeCode(typeof(TControl)) switch {
            TypeCode.UInt32 => material_scalar.uint32,
            TypeCode.Int32 => material_scalar.int32,
            TypeCode.UInt16 => material_scalar.uint16,
            TypeCode.Byte => material_scalar.uint8,
            _ => material_scalar.float32,
        };
        return new(new material_varying {
            offset = (uint)Unsafe.ByteOffset(ref Unsafe.As<TStage, byte>(ref stage), ref Unsafe.As<TControl, byte>(ref control(ref stage))),
            lanes = (uint)(Unsafe.SizeOf<TControl>() / scalar.Size),
            scalar = scalar,
            least = Lanes(least),
            most = Lanes(most),
            field = by,
        }, image);
    }

    private static Vector4 Lanes<TControl>(TControl value) where TControl : unmanaged
        => value is IConvertible and not float
            ? new(Convert.ToSingle(value, CultureInfo.InvariantCulture), 0f, 0f, 0f)
            : MaterialTexels.Padded(MemoryMarshal.Cast<TControl, float>(new ReadOnlySpan<TControl>(in value)));

    // --- [ORDER]

    public Seq<MaterialSurface> Ordered => Following([]);

    public MaterialSurface Formed(Func<string, Option<MaterialStage>> lookup)
        => lookup(Stage.Name).Filter(static stage => stage.Role is material_role.wear).Bind(_ => Before).Map(before => before.Formed(lookup)).IfNone(this);

    private Seq<MaterialSurface> Following(Seq<MaterialSurface> formed)
        => formed.Exists(held => ReferenceEquals(held, this)) ? formed
            : Seq(Before, Second).Somes().Fold(formed, static (held, surface) => surface.Following(held)).Add(this);
}
