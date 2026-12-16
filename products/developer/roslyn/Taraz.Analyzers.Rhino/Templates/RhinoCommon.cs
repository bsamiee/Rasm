#nullable enable
using Rhino.DocObjects;

namespace Taraz.Analyzers.Templates;

internal static class RhinoCommonTemplates {
    [Rule("TRZ2029")]
    internal static Template[] DefinitionInUse() => [
        new((InstanceDefinition definition, int level) => definition.InUse(level),
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length > 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length >= 1,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length != 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Any()),
        new((InstanceDefinition definition, int level) => !definition.InUse(level),
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length == 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length < 1,
            (InstanceDefinition definition, int level) => !definition.GetReferences(level).Any()),
    ];
}
