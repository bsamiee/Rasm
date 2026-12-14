#nullable enable
using System.Collections.Generic;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry;

namespace Taraz.Analyzers.Templates;

internal static class RhinoCommonTemplates {
    [Rule("TRZ2028", "`File3dm` reads one part of an archive by itself, where `Read` loads every table and object into a model that needs disposal.")]
    internal static Template[] ArchivePart() => [
        new((string path) => File3dm.ReadNotes(path), (string path) => File3dm.Read(path).Notes.Notes),
        new((string path) => File3dm.ReadArchiveVersion(path), (string path) => File3dm.Read(path).ArchiveVersion),
        new((string path) => File3dm.ReadEarthAnchorPoint(path), (string path) => File3dm.Read(path).EarthAnchorPoint),
        new((string path) => File3dm.ReadSettings(path).Settings, (string path) => File3dm.Read(path).Settings),
    ];

    [Rule("TRZ2029", "`InUse` answers from the instance definition, where `GetReferences` builds an object per reference to count them.")]
    internal static Template[] DefinitionInUse() => [
        new((InstanceDefinition definition, int level) => definition.InUse(level),
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length > 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length != 0),
        new((InstanceDefinition definition, int level) => !definition.InUse(level), (InstanceDefinition definition, int level) => definition.GetReferences(level).Length == 0),
    ];

    [Rule("TRZ2030", "`Append` joins a sequence of meshes in one call, where a call per mesh copies the joined mesh each time.")]
    internal static Template[] MeshAppend() => [
        new((Mesh joined, IEnumerable<Mesh> parts) => joined.Append(parts),
            (Mesh joined, IEnumerable<Mesh> parts) => {
                foreach (Mesh part in parts) joined.Append(part);
            }),
    ];
}
