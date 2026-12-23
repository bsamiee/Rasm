using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;

namespace Arches.Modeling;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchObjects {
    public static CustomObjectDefinition<Arch> Definition { get; } = new(
        DictionaryCodec.Json<Arch>(nameof(Arch), version: 2),
        ArchGeometry.Run,
        static (arch, motion) => arch.Moved(motion)) {
        Shell = static geometry => geometry switch {
            Curve curve => new ArchCurveObject(curve),
            Brep brep => new ArchBrepObject(brep),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
        },
        Accept = Some<Func<Conditions, Arch, Fin<Arch>>>(static (conditions, arch) => arch.Accepted(conditions.Tolerances.Absolute)),
        Parts = Some<Func<Conditions, Arch, IO<Seq<GeometryBase>>>>(ArchGeometry.Parts),
        Description = ("arch", "arches"),
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Guid("0328037c-264c-4563-9343-08d885e7d8ac")]
internal sealed class ArchCurveObject : DefinedCurveObject<ArchCurveObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchCurveObject() { }

    public ArchCurveObject(Curve curve) : base(curve) { }

    public static CustomObjectDefinition<Arch> Definition => ArchObjects.Definition;
}

[Guid("8fd97f96-9558-4296-9895-fd0f5c6f56c2")]
internal sealed class ArchBrepObject : DefinedBrepObject<ArchBrepObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchBrepObject() { }

    public ArchBrepObject(Brep brep) : base(brep) { }

    public static CustomObjectDefinition<Arch> Definition => ArchObjects.Definition;
}
