using System.Drawing;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChangeQueue;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BakeSide { Back, Front }

public enum BakeNeed { None, OneSided, DoubleSided }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BakeSurface(RhinoObject Owner) {
    public Seq<InstanceObject> Ancestry { get; init; }
    public Option<RenderMaterial> Material { get; init; }

    public unsafe IO<BakeNeed> Need(ChangeQueue.BakingFunctions functions, Guid renderer)
        => IO.lift(() => Native.Value<rasm_rhino_bake_need>(this, need => Pinned(surface => HostNative.rasm_rhino_texture_bake_need_read(&surface, (uint)functions, renderer, need))))
            .Map(static need => (need.needed, need.double_sided) switch {
                (false, _) => BakeNeed.None,
                (true, false) => BakeNeed.OneSided,
                (true, true) => BakeNeed.DoubleSided,
            })
            .OnMainThread;

    internal unsafe T Pinned<T>(Func<rasm_rhino_bake_surface, T> work) {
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

    public IO<BakedTexture> Run(TextureType channel) => IO.lift(() => Baked(channel)).OnMainThread;

    private unsafe Fin<BakedTexture> Baked(TextureType channel) {
        rasm_rhino_bake_state* state = stackalloc rasm_rhino_bake_state[1];
        return Native.Rows<rasm_rhino_text, string>(this, Native.Text, rows => Surface.Pinned(surface => {
            rasm_rhino_bake_request request = new() {
                surface = surface,
                channel = (uint)channel,
                width = Size.Width,
                height = Size.Height,
                front = Side is BakeSide.Front,
                asynchronous = Asynchronous,
                allow_cancel = AllowCancel,
            };
            return HostNative.rasm_rhino_texture_bake(&request, *rows, state);
        }))
            .Bind(names => (*state, names) switch {
                (rasm_rhino_bake_state.written, [var name]) => FilePath.From(name).Map(static BakedTexture (path) => new BakedTexture.Written(path)),
                (rasm_rhino_bake_state.written, _) => Fault.Of(RhinoReason.Missing, (Surface.Owner.Id, channel)),
                (rasm_rhino_bake_state.submitted, _) => Fin.Succ<BakedTexture>(new BakedTexture.Submitted()),
                (rasm_rhino_bake_state.canceled, _) => Fin.Succ<BakedTexture>(new BakedTexture.Canceled()),
            });
    }
}

public closed record BakedTexture {
    public sealed record Written(FilePath Path) : BakedTexture;

    public sealed record Submitted : BakedTexture;

    public sealed record Canceled : BakedTexture;
}
