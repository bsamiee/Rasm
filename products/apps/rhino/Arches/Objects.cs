using System.Runtime.InteropServices;
using Rasm.Rhino;
using Rasm.Rhino.Objects;

namespace Arches;

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("0328037c-264c-4563-9343-08d885e7d8ac")]
internal sealed class ArchProfile : DefinedCurveObject<ArchProfile, ArchState>, IDefined<ObjectDefinition<ArchState>> {
    public ArchProfile() { }

    public ArchProfile(Curve curve) : base(curve) { }

    public static ObjectDefinition<ArchState> Definition => ArchObjects.Definition;
}

[Guid("8fd97f96-9558-4296-9895-fd0f5c6f56c2")]
internal sealed class ArchSolid : DefinedBrepObject<ArchSolid, ArchState>, IDefined<ObjectDefinition<ArchState>> {
    public ArchSolid() { }

    public ArchSolid(Brep brep) : base(brep) { }

    public static ObjectDefinition<ArchState> Definition => ArchObjects.Definition;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchObjects {
    public static ObjectDefinition<ArchState> Definition { get; } =
        new(ArchState.Codec, static (tolerances, arch) => arch.Form.Geometry(tolerances, arch), static (arch, xform) => (Frame: arch.Span.Frame, Up: xform * arch.Span.Frame.YAxis) switch {
            var (frame, up) =>
                from span in ArchSpan.Validated(xform * arch.Span.Start, xform * arch.Span.End, Vector3d.CrossProduct(xform * frame.XAxis, up))
                let placed = span.Frame
                let scale = up * placed.YAxis
                from keystone in arch.Body.Keystone.Traverse(held => Keystone.Validated(held.Width, held.Projection * scale)).As()
                from body in ArchBody.Validated(arch.Body.Ring * scale, arch.Body.Depth * (xform * frame.ZAxis * placed.ZAxis), arch.Body.Voussoirs, keystone)
                select arch with { Span = span, Rise = arch.Rise * scale, Body = body },
        }) {
            Shell = static geometry => geometry switch {
                Curve curve => new ArchProfile(curve),
                Brep brep => new ArchSolid(brep),
                _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
            },
            Description = Some(("arch", "arches")),
        };
}
