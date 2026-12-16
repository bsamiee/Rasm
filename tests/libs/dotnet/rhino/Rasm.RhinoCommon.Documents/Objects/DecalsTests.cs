using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Host;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

public sealed class DecalsTests {
    [Fact]
    public async Task RemovingTheWiderDecalByCrcPreservesTheNarrowOneWithTheSameTexture() {
        var (horizontal, vertical) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from attributes in use(doc.CreateDefaultAttributes)
            let settings = new DecalCreateParams {
                TextureInstanceId = Guid.NewGuid(),
                DecalMapping = DecalMapping.Spherical,
                Radius = 1,
                VectorUp = Vector3d.ZAxis,
                VectorAcross = Vector3d.XAxis,
            }
            from narrow in use(() => Decal.Create(settings))
            from wide in use(() => Decal.Create(settings))
            from id in IO.lift(() => {
                narrow.SetHorzSweep(0, Math.PI / 4);
                narrow.SetVertSweep(-0.5, 0.5);
                wide.SetHorzSweep(0, Math.PI);
                wide.SetVertSweep(-0.25, 0.25);
                attributes.Decals.Add(narrow);
                attributes.Decals.Add(wide);
                return doc.Objects.AddPoint(Point3d.Origin, attributes);
            })
            from decals in DecalState.Read(doc.Objects.FindId(id).Attributes)
            let removed = Assert.Single(decals, static decal => decal.Horizontal.Length > Math.PI / 2)
            from changed in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), _ => [AttributeSteps.Decals(new DecalEdit.Remove(removed.Crc))])
            from survivor in use(() => Assert.Single(doc.Objects.FindId(id).Attributes.Decals))
            from angles in IO.lift(() => {
                survivor.HorzSweep(out double left, out double right);
                survivor.VertSweep(out double bottom, out double top);
                return (new Interval(left, right), new Interval(bottom, top));
            })
            select angles));

        Assert.Equal(new Interval(0, Math.PI / 4), horizontal);
        Assert.Equal(new Interval(-0.5, 0.5), vertical);
    }
}
