using System.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record CornerBuilding(Guid Lintel, Guid Sill, Guid Screen, Guid Window, Guid Masonry, Guid Old) {
    internal static CornerBuilding Of(RhinoDoc doc) {
        using RenderMaterial stock = Made("Old stock", Color.Firebrick);
        Guid old = stock.Id;
        using RenderMaterial stone = Made("Stone", Color.Beige);
        int masonry = doc.Layers.Add(new Layer { Name = "Masonry" });
        doc.Layers[masonry].RenderMaterial = doc.RenderMaterials.Find(old);

        using ObjectAttributes follows = new() { MaterialSource = ObjectMaterialSource.MaterialFromParent };
        using ObjectAttributes layered = new() { LayerIndex = masonry };
        using ObjectAttributes own = new() { MaterialSource = ObjectMaterialSource.MaterialFromObject, RenderMaterial = doc.RenderMaterials.Find(old) };
        using Brep part = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 1, 1, 1).ToBrep());
        InstanceDefinition pane = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Pane", "", Point3d.Origin, [part], [follows])];
        using InstanceReferenceGeometry glazing = new(pane.Id, Transform.Translation(0, 0, 2));
        int window = doc.InstanceDefinitions.Add("Window", "", Point3d.Origin, [part, part, part, glazing], [follows, own, layered, follows]);
        using InstanceReferenceGeometry held = new(doc.InstanceDefinitions[window].Id, Transform.Translation(3, 0, 0));
        int bay = doc.InstanceDefinitions.Add("Bay", "", Point3d.Origin, [held, part], [follows, layered]);

        Guid lintel = doc.Objects.AddBrep(part, layered);
        Assert.True(doc.Objects.Hide(doc.Objects.AddBrep(part, layered), ignoreLayerMode: true));
        _ = doc.Objects.AddBrep(part, own);
        _ = doc.Objects.AddInstanceObject(bay, Transform.Translation(0, 9, 0), layered);
        _ = doc.Objects.AddInstanceObject(window, Transform.Mirror(Point3d.Origin, Vector3d.XAxis));
        Guid sill = doc.Objects.AddBrep(part);
        using ObjRef painted = new(doc, sill, new ComponentIndex(ComponentIndexType.BrepFace, 0));
        Assert.True(stone.AssignTo([painted], RenderMaterial.AssignToSubFaceChoices.Keep, RenderMaterial.AssignToBlockChoices.Never, bInteractive: false));
        using Mesh screen = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 1, 1, 1);
        Assert.NotNull(screen);
        return new(lintel, sill, doc.Objects.AddMesh(screen), doc.Objects.AddInstanceObject(window, Transform.Translation(20, 0, 0)), doc.Layers[masonry].Id, old);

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
        ("a first coat on two faces", static corner => new MaterialTarget.Surfaces(Face(corner.Lintel, 0), Face(corner.Lintel, 2))),
        ("one face", static corner => new MaterialTarget.Surfaces(Face(corner.Sill, 2))),
        ("a previously painted face", static corner => new MaterialTarget.Surfaces(Face(corner.Sill, 0))),
        ("an object that keeps its painted face", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Sill))),
        ("an object with its faces cleared", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Sill)) { Faces = RenderMaterial.AssignToSubFaceChoices.Remove }),
        ("a face of a mesh", static corner => new MaterialTarget.Surfaces(new SurfaceTarget(corner.Screen, new ComponentIndex(ComponentIndexType.MeshFace, 0)))),
        ("one block", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Window))),
        ("every block like it", static corner => new MaterialTarget.Surfaces(SurfaceTarget.Whole(corner.Window)) { Blocks = RenderMaterial.AssignToBlockChoices.Always }),
        ("a layer", static corner => new MaterialTarget.ByLayer(new ComponentRef<Layer>(corner.Masonry))),
        ("everything that uses a material", static corner => new MaterialTarget.Uses(corner.Old)));

    public static TheoryData<string> Reaches => [.. s_reaches.Keys];

    private static SurfaceTarget Face(Guid id, int index) => new(id, new ComponentIndex(ComponentIndexType.BrepFace, index));

    [Theory]
    [MemberData(nameof(Reaches))]
    public async Task WhatIsReachedIsWhatRhinoSaysChangedAndOneUndoReturnsIt(string reach) {
        (HashSet<(Seq<Guid> Path, ComponentIndex Face)> reached, Guid assigned, HashMap<(Seq<Guid> Path, ComponentIndex Face), Guid> before,
            HashMap<(Seq<Guid> Path, ComponentIndex Face), Guid> after, HashMap<(Seq<Guid> Path, ComponentIndex Face), Guid> returned) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from corner in IO.lift(() => CornerBuilding.Of(doc))
                let target = s_reaches[reach](corner)
                from basic in use(static () => new Material { Name = "New", DiffuseColor = Color.SeaGreen })
                from made in Calls.Of(() => RenderMaterial.CreateBasicMaterial(basic, doc))
                from surfaces in target.Reached(doc)
                let reached = toHashSet(surfaces.Bind(static row => (row.Faces.IsEmpty ? Faces(row.Placed.Object) : row.Faces).Map(face => (row.Placed.Path, face))))
                from before in Worn(doc)
                from material in target.Assign(doc, made)
                let assigned = material.Id
                from after in Worn(doc)
                from undone in Calls.Accepted(doc.Undo)
                from returned in Worn(doc)
                select (reached, assigned, before, after, returned)));

        HashSet<(Seq<Guid> Path, ComponentIndex Face)> changed = toHashSet(after.Filter(id => id == assigned).Keys);
        Assert.NotEmpty(changed);
        Assert.Equal(changed, reached);
        Assert.Equal(before.RemoveRange(reached), after.RemoveRange(reached));
        Assert.Equal(before, returned);
    }

    [Fact]
    public async Task TwoFacesShareOnePaintAndClearingTheSecondLeavesTheFirst() {
        (int added, int cleared, bool restored) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from corner in IO.lift(() => CornerBuilding.Of(doc))
            from paint in Face(corner.Sill, 0).Material(doc)
            let second = new MaterialTarget.Surfaces(Face(corner.Sill, 2))
            from before in Worn(doc)
            let count = doc.Materials.Count
            from assigned in second.Assign(doc, paint)
            let added = doc.Materials.Count - count
            from cleared in second.Clear(doc)
            from after in Worn(doc)
            select (added, cleared, before == after)));

        Assert.Equal(0, added);
        Assert.Equal(1, cleared);
        Assert.True(restored);
    }

    [Fact]
    public async Task ARejectedFaceEditRemovesItsPaletteEvenWithUndoOff() {
        Error refusal = Error.New(nameof(ARejectedFaceEditRemovesItsPaletteEvenWithUndoOff));
        (Fin<Unit> outcome, Seq<Guid> before, Seq<Guid> after, bool restored) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from corner in IO.lift(() => CornerBuilding.Of(doc))
            from disabled in IO.lift(() => { doc.UndoRecordingEnabled = false; })
            let rows = IO.lift(() => toSeq(doc.Materials).Filter(static row => !row.IsDeleted).Map(static row => row.Id).Strict())
            from before in rows
            from original in Worn(doc)
            from basic in use(static () => new Material { Name = "Rejected", DiffuseColor = Color.SeaGreen })
            from made in Calls.Of(() => RenderMaterial.CreateBasicMaterial(basic, doc))
            let face = new MaterialTarget.Surfaces(Face(corner.Sill, 2))
            from outcome in Commits.Write(doc, face.Assign(doc, made).Map(unit) >> IO.fail<Unit>(refusal)).Try().Run().As()
            from after in rows
            from current in Worn(doc)
            select (outcome, before, after, original == current)));

        Assert.Same(refusal, outcome.RequireFailure());
        Assert.Equal(before, after);
        Assert.True(restored);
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
