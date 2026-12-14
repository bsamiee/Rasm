using System.Drawing;
using System.Runtime.Versioning;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChangeQueue;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BakeSide { Back = 0, Front = 1 }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BakeSurface(RhinoObject Owner) {
    public Seq<InstanceObject> Ancestry { get; init; }
    public Option<RenderMaterial> Material { get; init; }

    internal unsafe T WithNative<T>(Func<rasm_rhino_bake_surface, T> work) {
        uint[] parents = [.. Ancestry.Map(static instance => instance.RuntimeSerialNumber)];
        fixed (uint* held = parents) {
            T result = work(new rasm_rhino_bake_surface {
                ancestors = held,
                material = (void*)Material.Map(static material => material.CppPointer).IfNone(nint.Zero),
                ancestor_count = (nuint)parents.Length,
                document = Owner.Document?.RuntimeSerialNumber ?? 0,
                @object = Owner.RuntimeSerialNumber,
            });
            GC.KeepAlive(this);
            return result;
        }
    }
}

public sealed record TextureBake(BakeSurface Surface, Size Size, BakeSide Side) {
    public bool Asynchronous { get; init; }
    public bool AllowCancel { get; init; }
}

public sealed record BakeNeed(bool Needed, bool DoubleSided);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record BakedTexture {
    public sealed record Written(string Path) : BakedTexture;
    public sealed record Submitted(Option<string> Path) : BakedTexture;
    public sealed record Canceled : BakedTexture;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class TextureBaking {

    public static unsafe IO<BakeNeed> Needed(BakeSurface surface, ChangeQueue.BakingFunctions features, Guid renderer)
        => Native.Call<rasm_rhino_bake_need>(surface, (_, need) =>
            surface.WithNative(raw => NativeMethods.rasm_rhino_texture_bake_needed(&raw, (uint)features, renderer, need)))
        .Map(static need => new BakeNeed(need.needed, need.double_sided));

    public static unsafe IO<BakedTexture> Bake(TextureBake bake, TextureType channel)
        => (from path in use(static () => new StringHolder())
            from outcome in Native.Call<rasm_rhino_bake_state>((bake, channel), (_, state) =>
                bake.Surface.WithNative(surface => {
                    rasm_rhino_bake_request request = new() {
                        surface = surface,
                        channel = (uint)channel,
                        width = bake.Size.Width,
                        height = bake.Size.Height,
                        front = bake.Side is BakeSide.Front,
                        asynchronous = bake.Asynchronous,
                        allow_cancel = bake.AllowCancel,
                    };
                    return NativeMethods.rasm_rhino_texture_bake(&request, (void*)path.NonConstPointer(), state);
                }))
            select outcome switch {
                rasm_rhino_bake_state.written => (BakedTexture)new BakedTexture.Written(path.ToStringSafe()),
                rasm_rhino_bake_state.submitted => new BakedTexture.Submitted(Conversions.Present(path.ToStringSafe())),
                rasm_rhino_bake_state.canceled => new BakedTexture.Canceled(),
            }).Bracket();
}
