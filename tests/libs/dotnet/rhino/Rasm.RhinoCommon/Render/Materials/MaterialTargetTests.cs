using System.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CornerBuilding(Guid Sill, Guid Screen, Guid Window, Guid Masonry, Guid Old) {
    internal static CornerBuilding Of(RhinoDoc doc) {
        Guid old = Made("Old stock", Color.Firebrick).Id;
        RenderMaterial stone = Made("Stone", Color.Beige);
        int masonry = doc.Layers.Add(new Layer { Name = "Masonry" });
        doc.Layers[masonry].RenderMaterial = doc.RenderMaterials.Find(old);

        using ObjectAttributes follows = new() { MaterialSource = ObjectMaterialSource.MaterialFromParent };
        using ObjectAttributes layered = new() { LayerIndex = masonry };
        using ObjectAttributes own = new() { MaterialSource = ObjectMaterialSource.MaterialFromObject, RenderMaterial = doc.RenderMaterials.Find(old) };
        using Brep part = new BoundingBox(0, 0, 0, 1, 1, 1).ToBrep();
        InstanceDefinition pane = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Pane", "", Point3d.Origin, [part], [follows])];
        using InstanceReferenceGeometry glazing = new(pane.Id, Transform.Translation(0, 0, 2));
        int window = doc.InstanceDefinitions.Add("Window", "", Point3d.Origin, [part, part, part, glazing], [follows, own, layered, follows]);
        using InstanceReferenceGeometry held = new(doc.InstanceDefinitions[window].Id, Transform.Translation(3, 0, 0));
        int bay = doc.InstanceDefinitions.Add("Bay", "", Point3d.Origin, [held, part], [follows, layered]);

        _ = doc.Objects.AddBrep(part, layered);
        Assert.True(doc.Objects.Hide(doc.Objects.AddBrep(part, layered), ignoreLayerMode: true));
        _ = doc.Objects.AddBrep(part, own);
        _ = doc.Objects.AddInstanceObject(bay, Transform.Translation(0, 9, 0), layered);
        _ = doc.Objects.AddInstanceObject(window, Transform.Mirror(Point3d.Origin, Vector3d.XAxis));
        Guid sill = doc.Objects.AddBrep(part);
        using ObjRef painted = new(doc, sill, new ComponentIndex(ComponentIndexType.BrepFace, 0));
        Assert.True(stone.AssignTo([painted], RenderMaterial.AssignToSubFaceChoices.Keep, RenderMaterial.AssignToBlockChoices.Never, bInteractive: false));
        using Mesh screen = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 1, 1, 1);
        return new(sill, doc.Objects.AddMesh(screen), doc.Objects.AddInstanceObject(window, Transform.Translation(20, 0, 0)), doc.Layers[masonry].Id, old);

        RenderMaterial Made(string name, Color color) {
            using Material basic = new() { Name = name, DiffuseColor = color };
            RenderMaterial made = RenderMaterial.CreateBasicMaterial(basic, doc);
            Assert.True(doc.RenderMaterials.Add(made));
            return made;
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialTargetTests {
    private static readonly HashMap<string, Func<CornerBuilding, MaterialTarget>> s_reaches = HashMap<string, Func<CornerBuilding, MaterialTarget>>(
        ("one face", static corner => new MaterialTarget.Surfaces(new SurfaceTarget(corner.Sill, new ComponentIndex(ComponentIndexType.BrepFace, 2)))),
        ("an object that keeps its painted face", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Sill))),
        ("an object with its faces cleared", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Sill)) { Faces = RenderMaterial.AssignToSubFaceChoices.Remove }),
        ("a face of a mesh", static corner => new MaterialTarget.Surfaces(new SurfaceTarget(corner.Screen, new ComponentIndex(ComponentIndexType.MeshFace, 0)))),
        ("one block", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Window))),
        ("every block like it", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Window)) { Blocks = RenderMaterial.AssignToBlockChoices.Always }),
        ("a layer", static corner => new MaterialTarget.ByLayer(new ComponentRef<Layer>(corner.Masonry))),
        ("everything that uses a material", static corner => new MaterialTarget.Uses(corner.Old)));

    public static TheoryData<string> Reaches => [.. s_reaches.Keys];

    [Theory]
    [MemberData(nameof(Reaches))]
    public async Task WhatIsReachedIsWhatRhinoSaysChangedAndOneUndoReturnsIt(string reach) {
        (HashSet<(Seq<Guid> Path, ComponentIndex Face)> reached, HashSet<(Seq<Guid> Path, ComponentIndex Face)> changed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            IO.lift(() => CornerBuilding.Of(doc)).Bind(corner => Assigned(doc, s_reaches[reach](corner)))));

        Assert.NotEmpty(changed);
        Assert.Equal(changed, reached);
    }

    [Fact]
    public async Task OneBrickOfOneWindowIsPaintedAloneAndTheOtherWindowsKeepTheirs() {
        (HashSet<(Seq<Guid> Path, ComponentIndex Face)> brick, HashSet<(Seq<Guid> Path, ComponentIndex Face)> reached, HashSet<(Seq<Guid> Path, ComponentIndex Face)> changed) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from corner in IO.lift(() => CornerBuilding.Of(doc))
                from pieces in new ObjectTarget.Ids([corner.Window]).In(doc).Bind(static found => Instances.Placed(found))
                from faces in IO.lift(() => toHashSet(Faces(pieces[1].Object).Map(face => (pieces[1].Path, face))))
                from assigned in Assigned(doc, new MaterialTarget.Pieces(pieces[1].Path))
                select (faces, assigned.Reached, assigned.Changed)));

        Assert.Equal(brick, reached);
        Assert.Equal(brick, changed);
    }

    private static IO<(HashSet<(Seq<Guid> Path, ComponentIndex Face)> Reached, HashSet<(Seq<Guid> Path, ComponentIndex Face)> Changed)> Assigned(RhinoDoc doc, MaterialTarget target) {
        return from made in IO.lift(Made)
               from reached in target.Reached(doc).Map(static rows => toHashSet(rows.Bind(static row =>
                   (row.Faces.IsEmpty ? Faces(row.Placed.Object) : row.Faces).Map(face => (row.Placed.Path, face)))))
               from before in Worn(doc)
               from material in target.Assign(doc, made)
               from after in Worn(doc)
               from undone in IO.lift(() => Assert.True(doc.Undo()))
               from returned in Worn(doc)
               from compared in IO.lift(() => Assert.Equal(before, returned))
               select (reached, toHashSet(after.Filter(id => id == material.Id).Keys));

        RenderMaterial Made() {
            using Material basic = new() { Name = "New", DiffuseColor = Color.SeaGreen };
            return RenderMaterial.CreateBasicMaterial(basic, doc);
        }
    }

    private static IO<HashMap<(Seq<Guid> Path, ComponentIndex Face), Guid>> Worn(RhinoDoc doc)
        => from owners in ObjectTarget.All.InSpace(ActiveSpace.None).In(doc)
           from pieces in Instances.Placed(owners)
           from worn in IO.lift(() => toHashMap(pieces.GroupBy(static piece => piece.Owner.Id).SelectMany(static owned => owned.Zip(Shown(owned.First().Owner)))
               .SelectMany(static shown => Faces(shown.First.Object).Map(face => (
                   (shown.First.Path, face), shown.First.Object.GetRenderMaterial(face, Utilities.DefaultRenderPlugInId, shown.Second)?.Id ?? Guid.Empty)))))
           select worn;

    private static ObjectAttributes[] Shown(RhinoObject owner) {
        ObjectAttributes[] shown = [owner.Attributes];
        (owner as InstanceObject)?.Explode(explodeNestedInstances: true, out _, out shown, out _);
        return shown;
    }

    private static Seq<ComponentIndex> Faces(RhinoObject item)
        => item.Geometry is Brep brep ? toSeq(brep.Faces).Map(static face => face.ComponentIndex()).Strict() : [ComponentIndex.Unset];
}
