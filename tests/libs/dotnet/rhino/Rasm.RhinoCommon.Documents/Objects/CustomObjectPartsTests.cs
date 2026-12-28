using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed record Fence(params Seq<int> Posts);

[Guid("5d0f6a2c-6f0b-4c0e-9d5e-0b8f8b7a4a11")]
public sealed class FencePost : DefinedPointObject<FencePost, Fence>, IDefined<CustomObjectDefinition<Fence>> {
    public FencePost() { }

    private FencePost(Point point) : base(point) { }

    public static CustomObjectDefinition<Fence> Definition { get; } = new(
        DictionaryCodec.Json<Fence>(nameof(Fence), 1),
        static (_, _) => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, nameof(Fence))),
        static (fence, _) => fence) {
        Shell = static geometry => geometry is Point point ? new FencePost(point) : Fault.Of(RhinoReason.Mismatched, geometry),
        Parts = Some<Func<Conditions, Fence, Fin<Seq<ObjectPart>>>>(static (_, fence) => fence.Posts.Map(static (at, index) => new ObjectPart(new Key.Ordinal((uint)index), [at],
            at < 0 ? IO.fail<GeometryBase>(Fault.Of(RhinoReason.Declined, at)) : IO.lift<GeometryBase>(() => new Point(new Point3d(at, index, 0d))))).Strict()),
        Description = ("fence", "fences"),
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CustomObjectPartsTests {
    private static RhinoObject Owner(RhinoDoc doc, Guid id) => Assert.IsType<FencePost>(doc.Objects.FindId(id));

    private static Seq<(Guid Id, uint Serial, Point3d At, string Name)> Standing(RhinoDoc doc, Guid id)
        => toSeq(FencePost.Definition.ObjectIds(Owner(doc, id)).Map(part => Assert.IsType<FencePost>(doc.Objects.FindId(part)))
            .Map(static part => (part.Id, Serial: part.RuntimeSerialNumber, At: Assert.IsType<Point>(part.Geometry).Location, Name: part.Attributes.Name ?? ""))
            .OrderBy(static post => post.At.Y)).Strict();

    private static IO<Unit> Named(RhinoDoc doc, Guid id, string name)
        => (from attributes in Scopes.Acquired(Calls.Of(() => doc.Objects.FindId(id)?.Attributes.Duplicate()))
            from named in IO.lift(() => ignore(attributes.Name = name))
            from written in Calls.Accepted(() => doc.Objects.ModifyAttributes(id, attributes, quiet: true))
            select written).Bracket();

    [Fact]
    public Task MovingOnePostLeavesTheOthersUntouchedAndKeepsWhatWasGivenToIt()
        => RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in FencePost.Definition.Add(doc, new Fence(1, 2, 3))
            let laid = Standing(doc, id)
            from named in Named(doc, laid[1].Id, "Gate")
            let before = Standing(doc, id)
            from edited in Commits.Record(doc, nameof(Fence), FencePost.Definition.Edit(doc, Owner(doc, id), static _ => new Fence(1, 7, 3, 4)), new Redraw.Silent())
            let after = Standing(doc, id)
            from moved in IO.lift(() => {
                Assert.Equal([1d, 7d, 3d, 4d], after.Map(static post => post.At.X));
                Assert.Equal(before.Map(static post => post.Id), after.Take(3).Map(static post => post.Id));
                Assert.Equal("Gate", after[1].Name);
                Assert.Equal((before[2].Serial, false), (after[2].Serial, before[1].Serial == after[1].Serial));
                Assert.Equal(new Fence(1, 7, 3, 4), FencePost.Definition.State(Owner(doc, id)).ThrowIfFail());
            })
            from undone in Calls.Accepted(doc.Undo)
            from returned in IO.lift(() => {
                Assert.Equal(before.Map(static post => (post.Id, post.At, post.Name)), Standing(doc, id).Map(static post => (post.Id, post.At, post.Name)));
                Assert.Equal(new Fence(1, 2, 3), FencePost.Definition.State(Owner(doc, id)).ThrowIfFail());
            })
            select returned));

    [Fact]
    public async Task APostThatCannotBeBuiltLeavesTheWholeFenceAsItWas()
        => await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in FencePost.Definition.Add(doc, new Fence(1, 2, 3))
            let before = Standing(doc, id)
            from refused in FencePost.Definition.Edit(doc, Owner(doc, id), static _ => new Fence(9, 8, -1)).Map(static _ => false)
                | @catch(static error => error.HasReason(RhinoReason.Declined), static _ => IO.pure(true))
            from unchanged in IO.lift(() => {
                Assert.True(refused);
                Assert.Equal(before, Standing(doc, id));
                Assert.Equal(new Fence(1, 2, 3), FencePost.Definition.State(Owner(doc, id)).ThrowIfFail());
            })
            select unchanged));

    [Fact]
    public async Task APostDeletedAloneIsPutBackAndAWholeFenceStaysDeleted()
        => await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in FencePost.Definition.Add(doc, new Fence(1, 2, 3))
            let before = Standing(doc, id)
            from alone in Calls.Accepted(() => doc.Objects.Delete(before[2].Id, quiet: true))
            from settled in FencePost.Definition.Settled(doc)
            from whole in IO.lift(() => Assert.Equal(before.Map(static post => post.Id), Standing(doc, id).Map(static post => post.Id)))
            from all in Calls.Accepted(() => doc.Objects.Delete(before.Map(static post => post.Id), quiet: true) is 3)
            from again in FencePost.Definition.Settled(doc)
            from gone in IO.lift(() => Assert.Empty(doc.Objects))
            select gone));
}
