using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using SuperLinq;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SceneMember(RhinoObject Item, Seq<Guid> Objects, Option<string> Name) {
    public static Seq<RhinoObject> Placed(RhinoDoc doc)
        => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
        })).Strict();

    public static Seq<SceneMember> Of(Seq<RhinoObject> objects) {
        Func<InstanceDefinition, Seq<RhinoObject>> children = memo<InstanceDefinition, Seq<RhinoObject>>(
            static definition => Conversions.Rows(definition.GetObjects()).Strict());

        return toSeq(objects.AsEnumerable().SelectMany(top => SuperEnumerable.TraverseDepthFirst((Item: top, Ancestors: HashSet<Guid>()), row =>
                row.Item is InstanceObject { InstanceDefinition: { } definition } && !row.Ancestors.Contains(definition.Id)
                    ? children(definition).Map(child => (Item: child, Ancestors: row.Ancestors.Add(definition.Id))) : [])
                .Select(row => (Top: top, row.Item)))
            .GroupBy(static row => row.Item.Id)
            .Select(static group => new SceneMember(group.First().Item, toSeq(group.Select(static row => row.Top.Id).Distinct()).Strict(), Named(group.First().Top)))).Strict();
    }

    public static Option<string> Named(RhinoObject item)
        => Conversions.Present(item.Attributes.Name)
            | (item is InstanceObject { InstanceDefinition.Name: var block } ? Conversions.Present(block) : None);
}
