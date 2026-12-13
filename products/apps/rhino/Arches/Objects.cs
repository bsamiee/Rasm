using System.Runtime.InteropServices;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Objects;

namespace Arches;

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("0328037c-264c-4563-9343-08d885e7d8ac")]
internal sealed class ArchProfile : DefinedCurveObject<ArchProfile, ArchState>, IDefined<ObjectDefinition<ArchState>> {
    public ArchProfile() { }

    public ArchProfile(Curve curve) : base(curve) { }

    public static ObjectDefinition<ArchState> Definition => ArchState.Definition;
}

[Guid("8fd97f96-9558-4296-9895-fd0f5c6f56c2")]
internal sealed class ArchSolid : DefinedBrepObject<ArchSolid, ArchState>, IDefined<ObjectDefinition<ArchState>> {
    public ArchSolid() { }

    public ArchSolid(Brep brep) : base(brep) { }

    public static ObjectDefinition<ArchState> Definition => ArchState.Definition;
}
