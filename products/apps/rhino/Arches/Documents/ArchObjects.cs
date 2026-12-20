using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;

namespace Arches.Documents;

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("0328037c-264c-4563-9343-08d885e7d8ac")]
internal sealed class ArchCurveObject : DefinedCurveObject<ArchCurveObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchCurveObject() { }

    public ArchCurveObject(Curve curve) : base(curve) { }

    public static CustomObjectDefinition<Arch> Definition => Arch.Definition;
}

[Guid("8fd97f96-9558-4296-9895-fd0f5c6f56c2")]
internal sealed class ArchSolidObject : DefinedBrepObject<ArchSolidObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchSolidObject() { }

    public ArchSolidObject(Brep brep) : base(brep) { }

    public static CustomObjectDefinition<Arch> Definition => Arch.Definition;
}
