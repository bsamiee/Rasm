#nullable enable
using System.Linq;
using Rhino.DocObjects;
using Rhino.Geometry;

namespace Taraz.Templates;

internal static class RhinoCommonTemplates {
    [Rule("TRZ2029")]
    internal static Template[] DefinitionInUse() => [
        new((InstanceDefinition definition, int level) => definition.InUse(level),
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length > 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length >= 1,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length != 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Any(),
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is not [],
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is [_, ..],
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length is > 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length is >= 1,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length is not 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is { Length: > 0 },
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is { Length: >= 1 },
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is { Length: not 0 }),
        new((InstanceDefinition definition, int level) => !definition.InUse(level),
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length == 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length < 1,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length <= 0,
            (InstanceDefinition definition, int level) => !definition.GetReferences(level).Any(),
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is [],
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length is 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length is < 1,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length is <= 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is { Length: 0 },
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is { Length: < 1 },
            (InstanceDefinition definition, int level) => definition.GetReferences(level) is { Length: <= 0 }),
    ];

    [Rule("TRZ2050")]
    internal static Template[] CurveDirection() => [
        new((Curve first, Curve second) => Curve.DoDirectionsMatch(first, second),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd)
                < first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd)
                < first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart)
                < first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart)
                < first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd)
                <= first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd)
                <= first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart)
                <= first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart)
                <= first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd)
                < first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd)
                < first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart)
                < first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart)
                < first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd)
                <= first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd)
                <= first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart)
                <= first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart)
                <= first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd)),
        new((Curve first, Curve second) => !Curve.DoDirectionsMatch(first, second),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart)
                < first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd)
                < first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart)
                < first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd)
                < first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart)
                <= first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd)
                <= first.PointAtStart.DistanceTo(second.PointAtStart) + first.PointAtEnd.DistanceTo(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtStart.DistanceTo(second.PointAtEnd) + first.PointAtEnd.DistanceTo(second.PointAtStart)
                <= first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceTo(second.PointAtStart) + first.PointAtStart.DistanceTo(second.PointAtEnd)
                <= first.PointAtEnd.DistanceTo(second.PointAtEnd) + first.PointAtStart.DistanceTo(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart)
                < first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd)
                < first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart)
                < first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd)
                < first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart)
                <= first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd)
                <= first.PointAtStart.DistanceToSquared(second.PointAtStart) + first.PointAtEnd.DistanceToSquared(second.PointAtEnd),
            (Curve first, Curve second) => first.PointAtStart.DistanceToSquared(second.PointAtEnd) + first.PointAtEnd.DistanceToSquared(second.PointAtStart)
                <= first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart),
            (Curve first, Curve second) => first.PointAtEnd.DistanceToSquared(second.PointAtStart) + first.PointAtStart.DistanceToSquared(second.PointAtEnd)
                <= first.PointAtEnd.DistanceToSquared(second.PointAtEnd) + first.PointAtStart.DistanceToSquared(second.PointAtStart)),
    ];
}
