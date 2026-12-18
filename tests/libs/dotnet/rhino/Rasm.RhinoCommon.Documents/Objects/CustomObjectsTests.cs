using System.Runtime.InteropServices;
using CsCheck;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("b82732ea-de4c-47c3-8902-83552d9e6bf0")]
public sealed class StationPoint : DefinedPointObject<StationPoint, int>, IDefined<CustomObjectDefinition<int>> {
    public StationPoint() { }

    private StationPoint(Point point) : base(point) { }

    public static CustomObjectDefinition<int> Definition { get; } = new(
        DictionaryCodec.Json<int>(nameof(StationPoint), 1),
        static (_, distance) => IO.lift<GeometryBase>(() => new Point(new Point3d(distance, 0, 0))),
        static (distance, motion) => checked((int)(motion * new Point3d(distance, 0, 0)).X)) {
        Shell = static geometry => geometry is Point point ? new StationPoint(point) : Fault.Of(RhinoReason.Mismatched, geometry),
        Description = ("station", "stations"),
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CustomObjectsTests {

    // --- [DOCUMENT_OBJECTS]

    [Fact]
    public async Task SelectionPrioritizesTheTouchedStationAndSkipsUnrelatedGeometryWithoutAttachingData() {
        CustomObjectDefinition<int> definition = StationPoint.Definition;
        (Seq<int> forward, Seq<int> reverse, int before, int after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in definition.Add(doc, 17)
            from touched in definition.Add(doc, 23)
            let other = doc.Objects.AddPoint(Point3d.Origin)
            let ordinary = Assert.IsType<PointObject>(doc.Objects.FindId(other)).Geometry
            let count = ordinary.UserData.Count
            from selected in Calls.Accepted(() => doc.Objects.Select([first, other, touched]) is 3)
            from forward in definition.Selected(doc, first).Read
            from reverse in definition.Selected(doc, touched).Read
            select (forward, reverse, count, ordinary.UserData.Count)));

        Assert.Equal((Seq(17, 23), Seq(23, 17)), (forward, reverse));
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task EditingAStationRebuildsItsGeometryUnderTheSameIdAndUndoRestoresTheOldLocation() {
        CustomObjectDefinition<int> definition = StationPoint.Definition;
        (Point3d moved, Point3d restored, (string Singular, string Plural) names) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in definition.Add(doc, 17)
            from edited in Commits.Commit(doc, nameof(StationPoint),
                definition.Edit(doc, Assert.IsType<StationPoint>(doc.Objects.FindId(id)), static value => value + 6), new Redraw.Silent())
            let station = Assert.IsType<StationPoint>(doc.Objects.FindId(id))
            let location = Assert.IsType<Point>(station.Geometry).Location
            let names = (station.ShortDescription(plural: false), station.ShortDescription(plural: true))
            from undone in Calls.Accepted(doc.Undo)
            select (location, Assert.IsType<Point>(Assert.IsType<StationPoint>(doc.Objects.FindId(id)).Geometry).Location, names)));

        Assert.Equal(("station", "stations"), names);
        Assert.Equal((new Point3d(23, 0, 0), new Point3d(17, 0, 0)), (moved, restored));
    }

    // --- [FRAMES]

    [Fact]
    public void AReflectedFrameRetainsHandednessInTheSignedNormalScale()
        => ModelGrid.Frame.Select(ModelGrid.Mirror).Sample(static (frame, mirror) => {
            FrameChange change = FrameChange.Of(frame, mirror).ThrowIfFail();
            Assert.Equal(-1d, change.Scale.Z, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(mirror * frame.Origin, change.Frame.Origin, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(mirror * frame.PointAt(2, 3, 5),
                change.Frame.PointAt(2 * change.Scale.X, 3 * change.Scale.Y, 5 * change.Scale.Z), RhinoMath.SqrtEpsilon);
        });
}
