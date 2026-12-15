#nullable enable
using System.Collections.Generic;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry;

namespace Taraz.Analyzers.Templates;

internal static class RhinoCommonTemplates {
    [Rule("TRZ2031")]
    internal static Template[] ArchivePart() => [
        new((string path) => File3dm.ReadNotes(path), (string path) => File3dm.Read(path).Notes.Notes),
        new((string path) => File3dm.ReadArchiveVersion(path), (string path) => File3dm.Read(path).ArchiveVersion),
        new((string path) => File3dm.ReadEarthAnchorPoint(path), (string path) => File3dm.Read(path).EarthAnchorPoint),
        new((string path) => File3dm.ReadSettings(path).Settings, (string path) => File3dm.Read(path).Settings),
        new((string path) => File3dm.ReadSettings(path).StartSectionComments, (string path) => File3dm.Read(path).StartSectionComments),
        new((string path) => File3dm.ReadSettings(path).ApplicationName, (string path) => File3dm.Read(path).ApplicationName),
        new((string path) => File3dm.ReadSettings(path).CreatedBy, (string path) => File3dm.Read(path).CreatedBy),
        new((string path) => File3dm.ReadSettings(path).LastEditedBy, (string path) => File3dm.Read(path).LastEditedBy),
        new((string path) => File3dm.ReadSettings(path).Created, (string path) => File3dm.Read(path).Created),
        new((string path) => File3dm.ReadSettings(path).LastEdited, (string path) => File3dm.Read(path).LastEdited),
        new((string path) => File3dm.ReadSettings(path).Revision, (string path) => File3dm.Read(path).Revision),
    ];

    [Rule("TRZ2029")]
    internal static Template[] DefinitionInUse() => [
        new((InstanceDefinition definition, int level) => definition.InUse(level),
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length > 0,
            (InstanceDefinition definition, int level) => definition.GetReferences(level).Length != 0),
        new((InstanceDefinition definition, int level) => !definition.InUse(level), (InstanceDefinition definition, int level) => definition.GetReferences(level).Length == 0),
    ];

    [Rule("TRZ2030")]
    internal static Template[] MeshAppend() => [
        new((Mesh joined, IEnumerable<Mesh> parts) => joined.Append(parts),
            (Mesh joined, IEnumerable<Mesh> parts) => {
                foreach (Mesh part in parts) joined.Append(part);
            }),
    ];

    [Rule("TRZ2040")]
    internal static Template[] VectorAngle() => [
        new((Vector3d a, Vector3d b) => Vector3d.VectorAngle(a, b),
            (Vector3d a, Vector3d b) => Math.Acos(a * b),
            (Vector3d a, Vector3d b) => double.Acos(a * b),
            (Vector3d a, Vector3d b) => Math.Acos(Vector3d.Multiply(a, b)),
            (Vector3d a, Vector3d b) => Math.Acos(a * b / (a.Length * b.Length))),
    ];

    [Rule("TRZ2041")]
    internal static Template[] MeshesShaded() => [
        new((DisplayPipeline pipeline, IEnumerable<Mesh> meshes, GrasshopperDisplayMaterial material) => pipeline.DrawMeshesShaded(meshes, material),
            (DisplayPipeline pipeline, IEnumerable<Mesh> meshes, GrasshopperDisplayMaterial material) => {
                foreach (Mesh mesh in meshes) pipeline.DrawMeshShaded(mesh, material);
            }),
    ];
}
