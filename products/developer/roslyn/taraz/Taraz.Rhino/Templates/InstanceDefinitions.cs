#nullable enable
using System.Linq;
using Rhino.DocObjects;

namespace Taraz.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class InstanceDefinitionTemplates {
    [Rule("TRH0203")]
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
}
