using System.Drawing;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChangeQueue;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BakeSide { Back, Front }

public enum BakeNeed { None, OneSided, DoubleSided }

public sealed record BakeSurface(RhinoObject Owner) {
    public Seq<InstanceObject> Ancestry { get; init; }
    public Option<RenderMaterial> Material { get; init; }

    public static IO<RenderMaterial> Assigned(RhinoObject owner, ComponentIndex part, BakeSide side = BakeSide.Front)
        => Calls.Maybe(() => side switch {
            BakeSide.Front => owner.GetRenderMaterial(part),
            BakeSide.Back => owner.GetRenderMaterial(frontMaterial: false),
        }).Bind(material => material.Match(
            Some: IO.pure,
            None: () => Calls.Of(() => side switch {
                BakeSide.Front => owner.GetMaterial(part),
                BakeSide.Back => owner.GetMaterial(frontMaterial: false),
            }).Bind(basic => Scopes.Acquired(Calls.Of(() => RenderMaterial.FromMaterial(basic, owner.Document)))))).OnMainThread;

    public unsafe IO<BakeNeed> Need(ChangeQueue.BakingFunctions functions, Guid renderer)
        => IO.lift(() => Native.Value<rhino_bake_need>(this, need => Pinned(surface => HostNative.rhino_texture_bake_need_read(&surface, (uint)functions, renderer, need)), this))
            .Map(static need => (need.needed, need.double_sided) switch {
                (false, _) => BakeNeed.None,
                (true, false) => BakeNeed.OneSided,
                (true, true) => BakeNeed.DoubleSided,
            })
            .OnMainThread;

    internal unsafe rhino_status Pinned(Func<rhino_bake_surface, rhino_status> work) {
        uint[] parents = [.. Ancestry.Map(static instance => instance.RuntimeSerialNumber)];
        fixed (uint* held = parents) {
            return work(new rhino_bake_surface {
                ancestors = held,
                material = (void*)Material.Map(static material => material.CppPointer).IfNone(nint.Zero),
                ancestor_count = (nuint)parents.Length,
                document = Owner.Document?.RuntimeSerialNumber ?? 0,
                @object = Owner.RuntimeSerialNumber,
            });
        }
    }
}

public sealed record TextureBake(BakeSurface Surface, Size Size, BakeSide Side) {
    public bool Asynchronous { get; init; }
    public bool AllowCancel { get; init; }

    public unsafe IO<BakedTexture> Run(TextureType channel)
        => IO.lift(() => Native.Rows<rhino_bake_state, rhino_text, string>(this, Native.Text, (state, rows) => Surface.Pinned(surface => {
            rhino_bake_request request = new() {
                surface = surface, channel = (uint)channel, width = Size.Width, height = Size.Height, front = Side is BakeSide.Front,
                asynchronous = Asynchronous, allow_cancel = AllowCancel,
            };
            return HostNative.rhino_texture_bake(&request, rows, state);
        }), Surface).Bind(result => result switch {
            (rhino_bake_state.written, [var name]) => FilePath.From(name).Map(static BakedTexture (path) => new BakedTexture.Written(path)),
            (rhino_bake_state.written, _) => Fault.Of(RhinoReason.Missing, (Surface.Owner.Id, channel)),
            (rhino_bake_state.submitted, _) => new BakedTexture.Submitted(),
            (rhino_bake_state.canceled, _) => new BakedTexture.Canceled(),
        })).OnMainThread;
}

public closed record BakedTexture {
    public sealed record Written(FilePath Path) : BakedTexture;
    public sealed record Submitted : BakedTexture;
    public sealed record Canceled : BakedTexture;
}
