using System.Globalization;
using System.Xml.Linq;
using Arches.Placement;
using Arches.Viewport.Controls;
using Arches.Walls;
using Rasm.Masonry;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Arches.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class CommandSession : IAsyncLifetime {
    internal XDocument File { get; } = XDocument.Load(Path.ChangeExtension(RhinoPlatform.PlugInFile.To(), ".rui"));

    public async ValueTask InitializeAsync() => _ = await RhinoHost.RunAsync(RhinoHost.Applied<ArchesPlugIn>([.. Registered.Registration]));

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CommandTests(Fixtures fixtures, CommandSession session) : IClassFixture<CommandSession> {
    private static readonly MacroStep s_edit = MacroStep.Word(nameof(ArchEditing.Edit));

    private static Arch Stones => Springings.Semicircle with { Ring = new ArchRing(1d, 0.5) { Count = 5 } };

    // --- [READINGS]

    private static Seq<Guid> Present(RhinoDoc doc)
        => toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }).Select(static found => found.Id).Order());

    private static uint[] Undone(RhinoDoc doc) => [.. doc.GetUndoRecords().Select(static record => record.SerialNumber)];

    private static Seq<Guid> Parts(RhinoDoc doc, Guid arch) => ArchObjects.Definition.ObjectIds(ArchDocument.Live(doc, arch));

    private static Fin<Arch> State(RhinoDoc doc, Guid arch) => ArchObjects.Definition.State(ArchDocument.Live(doc, arch));

    private static bool Filled(RhinoDoc doc, Guid wall, Point3d at) {
        using Brep solid = Brep.TryConvertBrep(ArchDocument.Live(doc, wall).Geometry);
        return solid.IsPointInside(at, doc.ModelAbsoluteTolerance, strictlyIn: true);
    }

    // --- [SETUPS]

    private static IO<double> Metre(RhinoDoc doc)
        => from level in Viewports.With(doc, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
           select LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits);

    private static IO<(Guid Wall, Guid Arch)> Opened(RhinoDoc doc, Arch arch, double right = 10d)
        => from solid in use(() => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, right, 10d, 0d)))
           let wall = doc.Objects.AddBrep(solid)
           from id in ArchObjects.Definition.Add(doc, arch)
           from opened in WallOpening.Open(doc, wall, [id])
           select (wall, id);

    private static async Task RefusedAsync(RhinoDoc doc, Macro macro, ArchReason reason) {
        (Seq<Guid> objects, uint[] records, int history) = await RhinoHost.RunAsync(
            IO.lift(() => (Present(doc), Undone(doc), RhinoApp.CommandHistoryWindowText.Length)).OnMainThread);
        _ = await Expect.FailReasonAsync(RhinoHost.Native(macro.Run(doc)), RhinoReason.Declined);
        await RhinoHost.RunAsync(IO.lift(() => {
            Assert.Contains(reason.Message, RhinoApp.CommandHistoryWindowText[history..], StringComparison.Ordinal);
            Assert.Equal(objects, Present(doc));
            Assert.Equal(records, Undone(doc));
        }).OnMainThread);
    }

    // --- [PLACING]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ACircularToolbarMacroUsesTheFirstPickAsTheFootOrMiddleAndEndsOnTheSecondPick(bool centered) {
        string script = Assert.Single(session.File.Descendants("script").Select(static macro => macro.Value).Distinct(StringComparer.Ordinal),
            text => text.Contains(nameof(ArchType.Semicircular), StringComparison.Ordinal) && text.Contains(nameof(PlacementSession.BothSides), StringComparison.Ordinal) == centered);
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);

        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            let span = new Line(new Point3d(-3d * metre, metre, 0d), new Point3d(7d * metre, metre, 0d))
            let start = centered ? span.PointAt(0.5) : span.From
            from drawn in Calls.Script(doc, string.Create(CultureInfo.InvariantCulture, $"{script} _{nameof(PlacementSession.Plane)}=_{nameof(ArchPlane.CPlane)} {start} {span.To}"))
            from placed in IO.lift(() => {
                RhinoObject selected = Assert.Single(doc.Objects);
                Assert.True(selected.IsSelected(checkSubObjects: false) > 0);
                Curve curve = Assert.IsType<Curve>(selected.Geometry, exactMatch: false);
                RhinoHost.PointsClose(span.From, curve.PointAtStart, doc.ModelAbsoluteTolerance);
                RhinoHost.PointsClose(span.To, curve.PointAtEnd, doc.ModelAbsoluteTolerance);
                RhinoHost.PointsClose(new Point3d(2d * metre, 6d * metre, 0d), curve.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
            }).OnMainThread
            from undone in UndoRecords.Move(doc, -1)
            from removed in IO.lift(() => Assert.Empty(Present(doc))).OnMainThread
            select removed));
    }

    [Fact]
    public async Task ACrownPickedBelowTheSpringingsEndsTheCommandAndHangsTheArch() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            let crown = new Point3d(2d * metre, -metre, 0d)
            from drawn in (Macro.Of(ArchPlacement.Definition, MacroStep.Of(ArchPlacement.Type, ArchType.Segmental),
                Point3d.Origin, new Point3d(4d * metre, 0d, 0d), crown) with { Scripted = true }).Run(doc)
            from hung in IO.lift(() => RhinoHost.PointsClose(crown,
                Assert.IsType<Curve>(Assert.Single(doc.Objects).Geometry, exactMatch: false).PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance))
            select hung));
    }

    [Fact]
    public async Task ReplacingTheSecondPickRecomputesTheTudorLimitsAndARefusalPlacesNoArch() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            let command = Macro.Of(ArchPlacement.Definition, MacroStep.Of(ArchPlacement.Type, ArchType.Tudor)) with { Scripted = true, Entry = MacroEntry.Input }
            let picks = string.Create(CultureInfo.InvariantCulture, $"{command.Text.ThrowIfFail()} 0,0,0 {5d * metre},0,0 _Undo {4d * metre},0,0")
            from refused in Calls.Script(doc, string.Create(CultureInfo.InvariantCulture, $"{picks} {3d * metre}"))
                | @catch(static error => error.HasReason(RhinoReason.Declined), static _ => unitIO)
            from untouched in IO.lift(() => Assert.Empty(doc.Objects)).OnMainThread
            from drawn in Calls.Script(doc, string.Create(CultureInfo.InvariantCulture, $"{picks} {1.1 * metre}"))
            from corrected in IO.lift(() => {
                Curve arch = Assert.IsType<Curve>(Assert.Single(doc.Objects).Geometry, exactMatch: false);
                Assert.Equal(4d * metre, arch.PointAtEnd.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(1.1 * metre, arch.GetBoundingBox(accurate: true).Max.Y, doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select corrected));
    }

    [Theory]
    [InlineData(0.4, 0.1)]
    [InlineData(4d, -0.5)]
    public async Task PlacementFitsTheRequestedStoneCountAndAppliesSignedDepthOnce(double span, double depth) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        const int Count = 50;
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            let history = RhinoApp.CommandHistoryWindowText.Length
            from drawn in (Macro.Of(ArchPlacement.Definition,
                MacroStep.Of(ArchPlacement.Type, ArchType.Semicircular), MacroStep.Of(nameof(PlacementSession.Stones), value: true),
                MacroStep.Of(nameof(ArchParameters.StoneCount), (double)Count), MacroStep.Of(nameof(ArchRing.Depth), depth * metre),
                Point3d.Origin, new Point3d(span * metre, 0d, 0d)) with { Scripted = true }).Run(doc)
            from placed in IO.lift(() => {
                Seq<BoundingBox> stones = Present(doc).Map(id => Assert.IsType<Brep>(ArchDocument.Live(doc, id).Geometry).GetBoundingBox(accurate: true)).Strict();
                int fits = (int)double.Floor(span * double.Pi / 0.1);
                Assert.Equal(int.Min(Count, fits), stones.Count);
                Assert.Equal(Count > fits, RhinoApp.CommandHistoryWindowText[history..].Contains(MasonryReason.StonesThin.Message, StringComparison.Ordinal));
                Assert.Equal(double.Min(0d, -depth * metre), stones.Min(static stone => stone.Min.Z), doc.ModelAbsoluteTolerance);
                Assert.Equal(double.Max(0d, -depth * metre), stones.Max(static stone => stone.Max.Z), doc.ModelAbsoluteTolerance);
            })
            select placed));
    }

    [Fact]
    public async Task ANameTypedInAScriptOffersItsRiseAtTheCrownAndEnterTakesIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            from drawn in (Macro.Of(ArchPlacement.Definition, MacroStep.Of(nameof(ArchParameters.Name), "panj-o-haft tond"),
                MacroStep.Of(Point3d.Origin), MacroStep.Of(new Point3d(4d * metre, 0d, 0d)), MacroStep.Enter) with { Scripted = true }).Run(doc)
            from placed in ArchObjects.Definition.FindAll(doc)
            from standing in IO.lift(() => {
                ArchShape shape = Assert.Single(placed).State.Shape;
                Assert.Equal(ArchType.PanjOHaft, shape.Type);
                Assert.Equal(double.Sqrt(4.25 - 2d * double.Sqrt(2d)) - double.Sqrt(0.5), shape.Rise, 1e-9);
            })
            select standing));
    }

    // --- [EDITING]

    [Fact]
    public async Task AScriptAltersTheSecondArchOfARowAloneAndOneUndoMatchesItAgain() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            from span in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            from row in IO.lift(new Arch(ArchShape.First(ArchType.Semicircular), span).Rowed(new Arcade(3) { Piers = [metre] }))
            from id in ArchObjects.Definition.Add(doc, row)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            from edited in (Macro.Of(ArchPlacement.Definition, s_edit, MacroStep.Word("OneArch"), 2d,
                MacroStep.Of(ArchPlacement.Type, ArchType.Segmental), MacroStep.Enter, MacroStep.Enter) with { Scripted = true, Entry = MacroEntry.Input }).Run(doc)
            from altered in IO.lift(() => State(doc, id))
            from alone in IO.lift(() =>
                Assert.Equal([ArchType.Semicircular, ArchType.Segmental, ArchType.Semicircular], altered.Stood.Map(static bay => bay.Shape.Type)))
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => State(doc, id))
            from matched in IO.lift(() => Assert.True(returned.Coincides(row, doc.ModelAbsoluteTolerance)))
            select matched));
    }

    [Fact]
    public async Task SeparatingStonesNumbersTheGroupFromTheLeftAndUndoRestoresTheEditableRing() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        LengthUnit feet = LengthUnit.Feet;
        await RhinoHost.RunAsync(RhinoHost.Native(
            from assigned in Calls.Accepted(() => doc.ModelUnits == feet || doc.AdjustLengthUnits(modelUnits: true, feet, scale: false))
            let arch = Springings.Semicircle with { Ring = new ArchRing(1d, 0.5) { Count = 5, KeyWidth = 2d, Keystone = true, Projection = 1d } }
            from id in ArchObjects.Definition.Add(doc, arch)
            let ring = Present(doc)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            from separated in (Macro.Of(ArchEditing.Stones, MacroStep.Enter) with { Scripted = true }).Run(doc)
            from numbered in IO.lift(() => {
                RhinoObject[] stones = [.. Present(doc).Map(piece => ArchDocument.Live(doc, piece)).OrderBy(static stone => stone.Geometry.GetBoundingBox(accurate: true).Center.X)];
                Assert.Equal(5, stones.Length);
                Assert.Single(stones.Select(static stone => Assert.Single(stone.GetGroupList() ?? [])).Distinct());
                Assert.All(stones, (stone, index) => {
                    Assert.Equal((index + 1).ToString(CultureInfo.InvariantCulture), stone.Attributes.Name);
                    double area = (index is 2 ? 4d : 11d / 12d) * double.Pi;
                    Assert.Equal(area / 2d, Assert.IsType<Brep>(stone.Geometry).GetVolume(), area * doc.ModelAbsoluteTolerance);
                    Assert.EndsWith($" {feet.DisplaySymbol}³", stone.Attributes.GetUserString(nameof(VolumeMassProperties.Volume)), StringComparison.Ordinal);
                    Assert.True(ArchObjects.Definition.State(stone).IsFail);
                });
            }).OnMainThread
            from undone in UndoRecords.Move(doc, -1)
            from restored in IO.lift(() => {
                Assert.Equal(ring, Present(doc));
                Assert.Equal(arch.Ring, State(doc, id).ThrowIfFail().Ring);
            }).OnMainThread
            select restored));
    }

    // --- [WALLS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AWallIsCutInPlaceAndCutAgainWhenRhinoMovesItsRingAndUndoReturnsBoth(bool extruded) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        BoundingBox box = new(-10d, -1d, -2d, 10d, 10d, 0d);
        (Point3d left, Point3d right) = (new(-5.5, 1d, -1.75), new(7.5, 1d, -1.75));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use<GeometryBase>(() => extruded ? Extrusion.CreateBoxExtrusion(new Box(box), cap: true) : Brep.CreateFromBox(box))
            let wall = doc.Objects.Add(solid)
            from ring in ArchObjects.Definition.Add(doc, Stones)
            from picked in Calls.Accepted(() => doc.Objects.Select(wall))
            from opened in Macro.Of(WallOpening.Definition).Run(doc)
            from cut in IO.lift(() => {
                Assert.Equal(wall.Cons(Parts(doc, ring)).Order(), Present(doc));
                Assert.Equal(2d, WallOpening.Current(doc, ring, State(doc, ring).ThrowIfFail()).Wall.ToFin().ThrowIfFail().Depth, doc.ModelAbsoluteTolerance);
                Assert.Equal((false, true), (Filled(doc, wall, left), Filled(doc, wall, right)));
            })
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from selected in Calls.Accepted(() => doc.Objects.Select(Parts(doc, ring)) is 5)
            let records = doc.GetUndoRecords().Length
            from moved in Calls.Script(doc, "! _Move w0,0,0 w2,0,0")
            from recut in IO.lift(() => {
                Assert.Equal((true, false), (Filled(doc, wall, left), Filled(doc, wall, right)));
                Assert.InRange(doc.GetUndoRecords().Length - records, 1, 2);
            })
            from undone in UndoRecords.Move(doc, records - doc.GetUndoRecords().Length)
            from returned in IO.lift(() => {
                Assert.Equal((false, true), (Filled(doc, wall, left), Filled(doc, wall, right)));
                RhinoHost.PointsClose(new(-5d, 0d, 0d), State(doc, ring).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance);
            })
            select returned));
    }

    [Fact]
    public async Task AMovedWallTakesItsArchAlongOnceAndIsWholeAgainWhenTheArchIsDeleted() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d before, Point3d after) = (new(-4.5, 1d, -1d), new(6.5, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from cut in Opened(doc, Springings.Semicircle)
            from walled in Calls.Accepted(() => doc.Objects.Select(cut.Wall))
            from moved in Calls.Script(doc, "! _Move w0,0,0 w3,0,0")
            from carried in IO.lift(() => {
                RhinoHost.PointsClose(new(-2d, 0d, 0d), State(doc, cut.Arch).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance);
                Assert.Equal((true, false), (Filled(doc, cut.Wall, before), Filled(doc, cut.Wall, after)));
            })
            from together in Calls.Accepted(() => doc.Objects.Select(cut.Wall) && doc.Objects.Select(cut.Arch))
            from pair in Calls.Script(doc, "! _Move w0,0,0 w1,0,0")
            from once in IO.lift(() =>
                RhinoHost.PointsClose(new(-1d, 0d, 0d), State(doc, cut.Arch).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance))
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from chosen in Calls.Accepted(() => doc.Objects.Select(cut.Arch))
            let records = doc.GetUndoRecords().Length
            from deleted in Calls.Script(doc, "! _Delete")
            from whole in IO.lift(() => {
                Assert.Equal([cut.Wall], Present(doc));
                Assert.True(Filled(doc, cut.Wall, after));
            })
            from undone in UndoRecords.Move(doc, records - doc.GetUndoRecords().Length)
            from returned in IO.lift(() => {
                Assert.Equal(new[] { cut.Wall, cut.Arch }.Order(), Present(doc));
                Assert.False(Filled(doc, cut.Wall, after));
            })
            select returned));
    }

    [Fact]
    public async Task ACrownPulledDownFillsTheWallAboveItInTheSameUndoStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Point3d crown = new(0d, 4d, -1d);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metres in IO.lift(() => LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters))
            from cut in Opened(doc, Springings.Semicircle)
            from selected in Calls.Accepted(() => doc.Objects.Select(cut.Arch))
            let records = doc.GetUndoRecords().Length
            from pulled in ArchDocument.Pulled(doc, cut.Arch, ArchParameters.Rise, 5d * metres, 3d * metres)
            from lowered in IO.lift(() => Assert.Equal((true, records + 1), (Filled(doc, cut.Wall, crown), doc.GetUndoRecords().Length)))
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => {
                Assert.False(Filled(doc, cut.Wall, crown));
                Assert.Equal(5d, State(doc, cut.Arch).ThrowIfFail().Rise, doc.ModelAbsoluteTolerance);
            })
            select returned));
    }

    [Fact]
    public async Task UndoingTheWallStepAloneIsLeftToRedoAndMadeGoodAtTheNextChangeOfTheModel() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d before, Point3d after) = (new(-4.5, 1d, -1d), new(6.5, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from cut in Opened(doc, Springings.Semicircle)
            let records = doc.GetUndoRecords().Length
            from shifted in Commits.Commit(doc, "Shift", ObjectEdits.Transform(doc, new ObjectTarget.Ids([cut.Arch]), Transform.Translation(3d, 0d, 0d)))
            from turned in MainLoop.Turn
            from followed in IO.lift(() =>
                Assert.Equal((true, false, records + 2), (Filled(doc, cut.Wall, before), Filled(doc, cut.Wall, after), doc.GetUndoRecords().Length)))
            from undone in UndoRecords.Move(doc, -1)
            from looked in Calls.Script(doc, "! _SelNone")
            from idle in MainLoop.Turn
            from left in IO.lift(() =>
                Assert.Equal((false, true, 1), (Filled(doc, cut.Wall, before), Filled(doc, cut.Wall, after), doc.GetRedoRecords().Length)))
            from drawn in Calls.Script(doc, "! _Point w0,50,0")
            from agreed in IO.lift(() => Assert.Equal((true, false), (Filled(doc, cut.Wall, before), Filled(doc, cut.Wall, after))))
            select agreed));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public async Task AnArchDeletedOutOfItsRowIsPutBackAndTheWallKeepsBothOpeningsUntilItIsRestored(int bay) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d first, Point3d second) = (new(3d, 1d, -1d), new(15d, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from row in IO.lift(Springings.Semicircle.Rowed(new Arcade(2) { Piers = [2d] }))
            from cut in Opened(doc, row, right: 22d)
            let parts = Parts(doc, cut.Arch)
            from chosen in Calls.Accepted(() => doc.Objects.Select(parts[bay]))
            from deleted in Calls.Script(doc, "! _Delete")
            from returned in IO.lift(() => Assert.Equal(parts.Order(), Parts(doc, cut.Arch).Order()))
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from walled in Calls.Accepted(() => doc.Objects.Select(cut.Wall))
            from moved in Calls.Script(doc, "! _Move w0,0,0 w3,0,0")
            from kept in IO.lift(() => Assert.Equal((false, false), (Filled(doc, cut.Wall, first), Filled(doc, cut.Wall, second))))
            from freed in IO.lift(doc.Objects.UnselectAll)
            from restored in (Macro.Of(WallOpening.Definition, MacroStep.Word("Restore"), MacroStep.Of(cut.Wall)) with { Scripted = true }).Run(doc)
            from whole in IO.lift(() => Assert.Equal((true, true), (Filled(doc, cut.Wall, first), Filled(doc, cut.Wall, second))))
            select whole));
    }

    [Fact]
    public async Task AStoneArchCopiedAlongItsWallCutsASecondOpeningInTheSameUndoStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d first, Point3d second) = (new(0d, 1d, -1d), new(16d, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from cut in Opened(doc, Stones, right: 30d)
            let standing = Present(doc)
            let records = doc.GetUndoRecords().Length
            from copied in WallOpening.Following(doc, "Copy", ObjectEdits.Transform(doc,
                new ObjectTarget.Ids(Parts(doc, cut.Arch)), Transform.Translation(16d, 0d, 0d), deleteOriginal: false))
            from arches in ArchObjects.Definition.FindAll(doc)
            from doubled in IO.lift(() => {
                Assert.Equal((2, records + 1), (arches.Count, doc.GetUndoRecords().Length));
                Assert.Equal((false, false), (Filled(doc, cut.Wall, first), Filled(doc, cut.Wall, second)));
            })
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => {
                Assert.Equal(standing, Present(doc));
                Assert.Equal((false, true), (Filled(doc, cut.Wall, first), Filled(doc, cut.Wall, second)));
            })
            select returned));
    }

    [Fact]
    public async Task ACutWallStatesItsStonesInMetersAndForgetsThemWithTheOpening() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metres in IO.lift(() => LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters))
            from cut in Opened(doc, Springings.Semicircle with { Ring = new ArchRing(1d, 0.5) { Count = 5, Rings = 2, Step = 0.1 } })
            from stated in IO.lift(() => {
                Placed<MasonryOpening> opening = Assert.Single(CutWall.Openings.Read(ArchDocument.Live(doc, cut.Wall)).ThrowIfFail().IfNone([]));
                Assert.Equal(18d * double.Pi, opening.Value.Outline.Area / (metres * metres), 1e-6);
                Assert.Equal((0.5, -0.1), (double.Round(opening.Value.Depth / metres, 9), double.Round(opening.Value.Units[0].Kind.Projection / metres, 9)));
                Assert.Equal(Parts(doc, cut.Arch).Count, opening.Value.Units.Map(static unit => unit.Element).Distinct().Count);
                RhinoHost.PointsClose(new(1d, 6d, -0.5), opening.ToModel * new Point3d(metres, 6d * metres, 0.5 * metres), doc.ModelAbsoluteTolerance);
            })
            from restored in WallOpening.For(doc, cut.Arch, restore: true)
            from forgotten in IO.lift(() => Assert.Empty(CutWall.Openings.Read(ArchDocument.Live(doc, cut.Wall)).ThrowIfFail().IfNone([])))
            select forgotten));
    }

    [Fact]
    public async Task AWallOpeningCutsOnlyTheLeafTouchingTheArchAndRestoreRecoversBothLeaves() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d atOpening, Point3d behindOpening) = (new(0d, 1d, -1d), new(0d, 1d, -11d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from front in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)))
            from back in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -12d, 10d, 10d, -10d)))
            from assembled in IO.lift(() => front.Append(back))
            let wall = doc.Objects.AddBrep(front)
            from placed in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall))
            from cut in Macro.Of(WallOpening.Definition).Run(doc)
            from freed in IO.lift(() => Assert.Equal((false, true), (Filled(doc, wall, atOpening), Filled(doc, wall, behindOpening))))
            from restored in WallOpening.For(doc, placed, restore: true)
            from repaired in IO.lift(() => {
                Assert.Equal((true, true), (Filled(doc, wall, atOpening), Filled(doc, wall, behindOpening)));
                Assert.Equal(new[] { wall, placed }.Order(), Present(doc));
            })
            select repaired));
    }

    [Fact]
    public async Task OneMacroDrawsSevenLancetsOnUnequalPiersIntoASlopedWallAndOneUndoRemovesThem() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        double[] starts = [2d, 5.5, 9d, 13d, 16.5, 20d, 24d];
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            from outline in use(() => new PolylineCurve([
                Point3d.Origin, new(40d * metre, 0d, 0d), new(40d * metre, 0d, 10d * metre), new(0d, 0d, 6d * metre), Point3d.Origin]))
            from solid in use(() => Extrusion.Create(outline, metre / 2d, cap: true))
            let wall = doc.Objects.AddExtrusion(solid)
            let within = solid.GetBoundingBox(accurate: true).Center.Y
            let records = doc.GetUndoRecords().Length
            from drawn in (Macro.Of(ArchPlacement.Definition,
                MacroStep.Word("Wall"), MacroStep.Of(wall), MacroStep.Of(ArchPlacement.Type, ArchType.Lancet),
                MacroStep.Of(nameof(Arcade.Bays), 7d), MacroStep.Of(nameof(Arcade.Piers), string.Create(CultureInfo.InvariantCulture, $"{metre / 2d},{metre / 2d},{metre}")),
                MacroStep.Of(nameof(ArchParameters.Rise), 3.2 * metre), new Point3d(2d * metre, 0d, 0d), new Point3d(5d * metre, 0d, 0d)) with { Scripted = true }).Run(doc)
            from placed in ArchObjects.Definition.FindAll(doc)
            from standing in IO.lift(() => {
                Seq<Arch> bays = Assert.Single(placed).State.Stood;
                Assert.All(ArchObjects.Definition.ObjectIds(placed[0].Owner), id => Assert.True(ArchDocument.Live(doc, id).IsSelected(checkSubObjects: false) > 0));
                Assert.Equal(starts, bays.Map(bay => double.Round(bay.Span.Start.X / metre, 6)));
                Assert.All(bays, bay => Assert.Equal(3.2, bay.Top.Z / metre, 1e-6));
                Assert.All(starts, start => Assert.False(Filled(doc, wall, new Point3d((start + 1.5) * metre, within, metre))));
                Assert.Equal(records + 1, doc.GetUndoRecords().Length);
            })
            from undone in UndoRecords.Move(doc, -1)
            from whole in IO.lift(() => {
                Assert.Equal([wall], Present(doc));
                Assert.All(starts, start => Assert.True(Filled(doc, wall, new Point3d((start + 1.5) * metre, within, metre))));
            })
            select whole));
    }

    // --- [REFUSALS]

    [Fact]
    public async Task AnArchOnAParallelWallCannotCutThisWallOrChangeTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from wall in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -22d, 10d, 10d, -20d)))
            let id = doc.Objects.AddBrep(wall)
            from added in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from picked in Calls.Accepted(() => doc.Objects.Select(id))
            select picked).Bracket().OnMainThread);
        await RefusedAsync(doc, Macro.Of(WallOpening.Definition), ArchReason.WallMissed);
    }

    [Fact]
    public async Task ALineAmongRingsRefusesSeparationWithoutLeavingLooseStonesOrDeletingAnArch() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from ring in ArchObjects.Definition.Add(doc, Stones)
            from line in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from selected in Calls.Accepted(() => doc.Objects.Select(ring) && doc.Objects.Select(line))
            select selected).OnMainThread);
        await RefusedAsync(doc, Macro.Of(ArchEditing.Stones, MacroStep.Enter) with { Scripted = true }, ArchReason.Line);
    }
}
