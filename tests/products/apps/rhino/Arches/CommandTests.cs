using System.Globalization;
using System.Xml.Linq;
using Arches.Placement;
using Arches.Viewport.Controls;
using Arches.Walls;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI;
using Xunit;

namespace Arches.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class CommandSession : IAsyncLifetime {
    internal XDocument File { get; } = XDocument.Load(Path.ChangeExtension(RhinoPlatform.PlugInFile.To(), ".rui"));

    public async ValueTask InitializeAsync() => _ = await RhinoHost.RunAsync(RhinoHost.Applied<ArchesPlugIn>());

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CommandTests(Fixtures fixtures, CommandSession session) : IClassFixture<CommandSession> {
    private static Arch Stones => Springings.Semicircle with { Ring = new ArchRing(1d, 0.5) { Count = 5 } };

    // --- [READINGS]

    private static Seq<Guid> Present(RhinoDoc doc)
        => toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }).Select(static found => found.Id).Order()).Strict();

    private static Seq<Guid> Parts(RhinoDoc doc, Guid arch) => ArchObjects.Definition.ObjectIds(ArchDocument.Live(doc, arch));

    private static Fin<Arch> State(RhinoDoc doc, Guid arch) => ArchObjects.Definition.State(ArchDocument.Live(doc, arch));

    private static bool Filled(RhinoDoc doc, Guid wall, Point3d at) {
        using Brep solid = Assert.IsType<Brep>(Brep.TryConvertBrep(ArchDocument.Live(doc, wall).Geometry));
        return solid.IsPointInside(at, doc.ModelAbsoluteTolerance, strictlyIn: true);
    }

    // --- [SETUPS]

    private static IO<double> Metre(RhinoDoc doc)
        => from level in Viewports.With(doc, ViewportTarget.Active, static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
           select LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits);

    private static IO<(Guid Wall, Guid Arch)> Opened(RhinoDoc doc, Arch arch, double right = 10d)
        => from solid in use(() => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, right, 10d, 0d)))
           let wall = doc.Objects.AddBrep(solid)
           from id in ArchObjects.Definition.Add(doc, arch)
           from opened in WallOpening.Open(doc, wall, [id])
           select (wall, id);

    private static async Task RefusedAsync(RhinoDoc doc, Macro macro, ArchReason reason) {
        (Seq<Guid> objects, uint[] records, int history) = await RhinoHost.RunAsync(
            IO.lift(() => (Present(doc), ArchDocument.Undone(doc), RhinoApp.CommandHistoryWindowText.Length)).OnMainThread);
        _ = await Expect.FailReasonAsync(RhinoHost.Native(macro.Run(doc)), RhinoReason.Declined);
        await RhinoHost.RunAsync(IO.lift(() => {
            Assert.Contains(reason.Message, RhinoApp.CommandHistoryWindowText[history..], StringComparison.Ordinal);
            Assert.Equal(objects, Present(doc));
            Assert.Equal(records, ArchDocument.Undone(doc));
        }).OnMainThread);
    }

    // --- [PLACING]

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task TheCircularToolbarUsesTheFirstPickAsTheFootOrMiddleAndEndsOnTheSecondPick(bool named, bool centered) {
        XElement[] toolbars = [.. session.File.Descendants("tool_bar")];
        XElement toolbar = Assert.Single(toolbars, static row => string.Equals(row.Element("text")?.Element("locale_1033")?.Value, nameof(Arches), StringComparison.Ordinal));
        XElement circular = Assert.Single(toolbar.Elements("tool_bar_item"),
            static row => string.Equals(row.Element("text")?.Element("locale_1033")?.Value, nameof(ArchFamily.Circular), StringComparison.Ordinal));
        Guid flyoutId = (Guid)Assert.Single(circular.Elements("link"));
        XElement flyout = Assert.Single(toolbars, row => (Guid?)row.Attribute("guid") == flyoutId);
        XElement semicircular = Assert.Single(flyout.Elements("tool_bar_item"),
            static row => string.Equals(row.Element("text")?.Element("locale_1033")?.Value, nameof(ArchType.Semicircular), StringComparison.Ordinal));
        Guid macroId = (Guid)Assert.Single((named ? semicircular : circular).Elements(centered ? "right_macro_id" : "left_macro_id"));
        XElement macro = Assert.Single(session.File.Descendants("macro_item"), row => (Guid?)row.Attribute("guid") == macroId);
        string script = Assert.Single(macro.Elements("script")).Value;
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
                Assert.Contains(ArchType.Semicircular.Title, Assert.Single(doc.GetUndoRecords()).Description, StringComparison.OrdinalIgnoreCase);
            }).OnMainThread
            from undone in UndoRecords.Move(doc, -1)
            from removed in IO.lift(() => Assert.Empty(Present(doc))).OnMainThread
            select removed));
    }

    public static TheoryData<string, double, bool> Placements
        => new(ProfilesTests.Proportions.Select(static row => {
            (string key, double proportion) = row.Data;
            return (key, 4d * proportion, ArchType.Get(key).Own.IsSome);
        })) {
            { nameof(ArchType.Segmental), -1d, true },
            { nameof(ArchType.Segmental), 2d, true },
            { nameof(ArchType.PointedHorseshoe), 4d, true },
            { nameof(ArchType.Drop), 3d, true },
            { nameof(ArchType.Elliptical), 1d, true },
            { nameof(ArchType.CamberedJack), 0.2, true },
        };

    [Theory]
    [MemberData(nameof(Placements))]
    public async Task AScriptNamingAnyProfileEndsOnItsLastPickAndSelectsTheArch(string type, double height, bool chosen) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            let end = new Point3d(4d * metre, 0d, 0d)
            let top = new Point3d(2d * metre, height * metre, 0d)
            let crown = chosen ? Seq(MacroStep.Of(top)) : []
            from drawn in (Macro.Of(ArchPlacement.Definition,
                [MacroStep.Of(ArchPlacement.Type, ArchType.Get(type)), Point3d.Origin, end, .. crown]) with { Scripted = true }).Run(doc)
            from placed in IO.lift(() => {
                RhinoObject selected = Assert.Single(doc.Objects);
                Assert.True(selected.IsSelected(checkSubObjects: false) > 0);
                Assert.Equal(ArchType.Get(type), State(doc, selected.Id).ThrowIfFail().Shape.Type);
                Curve line = Assert.IsType<Curve>(selected.Geometry, exactMatch: false);
                RhinoHost.PointsClose(end, line.PointAtEnd, doc.ModelAbsoluteTolerance);
                RhinoHost.PointsClose(top, line.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
            })
            select placed));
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

    // --- [EDITING]

    [Fact]
    public async Task OppositeJambAnglesTypedIntoTheEditOptionSkewTheBackWithoutChangingItsWidth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in Metre(doc)
            from span in IO.lift(Springings.Span.Reaching(10d * metre))
            from id in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Semicircular), span) { Ring = new ArchRing(metre, 2d * metre) { Count = 5 } })
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            from edited in (Macro.Of(ArchPlacement.Definition, MacroStep.Word(nameof(ArchEditing.Edit)), MacroStep.Of(nameof(ArchRing.LeftJamb), -45d),
                MacroStep.Of(nameof(ArchRing.RightJamb), 45d), MacroStep.Enter) with { Scripted = true, Entry = MacroEntry.Input }).Run(doc)
            from measured in IO.lift(() => {
                Seq<Brep> stones = Parts(doc, id).Map(stone => Assert.IsType<Brep>(ArchDocument.Live(doc, stone).Geometry)).Strict();
                BoundingBox back = new(stones.SelectMany(static stone => stone.Vertices).Select(static vertex => vertex.Location)
                    .Where(point => double.Abs(point.Z + 2d * metre) <= doc.ModelAbsoluteTolerance));
                Assert.Equal(-4d * metre, back.Min.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(8d * metre, back.Max.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(-6d * metre, stones.Min(static stone => stone.GetBoundingBox(accurate: true).Min.X), doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select measured));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SeparatingStonesNumbersTheGroupFromTheLeftAndUndoRestoresTheEditableRing(bool imperial) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        LengthUnit length = imperial ? LengthUnit.Feet : LengthUnit.Millimeters;
        await RhinoHost.RunAsync(RhinoHost.Native(
            from assigned in Calls.Accepted(() => doc.ModelUnits == length || doc.AdjustLengthUnits(modelUnits: true, length, scale: false))
            let metre = LengthUnit.Scale(in LengthUnit.Meters, in length)
            from span in IO.lift(Springings.Span.Reaching(10d * metre))
            let arch = new Arch(ArchShape.First(ArchType.Semicircular), span) {
                Ring = new ArchRing(metre, metre / 2d) { Count = 5, KeyWidth = 2d, Keystone = true, Projection = 1d },
            }
            from id in ArchObjects.Definition.Add(doc, arch)
            let ring = Present(doc)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            from separated in (Macro.Of(ArchEditing.Stones, MacroStep.Enter) with { Scripted = true }).Run(doc)
            from numbered in IO.lift(() => {
                Assert.Null(doc.Objects.FindId(id));
                RhinoObject[] stones = [.. Present(doc).Map(piece => ArchDocument.Live(doc, piece)).OrderBy(static stone => stone.Geometry.GetBoundingBox(accurate: true).Center.X)];
                Assert.Equal(5, stones.Length);
                Assert.Single(stones.Select(static stone => Assert.Single(stone.GetGroupList() ?? [])).Distinct());
                Assert.All(stones, (stone, index) => {
                    Assert.Equal((index + 1).ToString(CultureInfo.InvariantCulture), stone.Attributes.Name);
                    Brep block = Assert.IsType<Brep>(stone.Geometry);
                    Assert.True(block.IsSolid);
                    double area = (index is 2 ? 4d : 11d / 12d) * double.Pi * metre * metre;
                    double volume = block.GetVolume();
                    Assert.Equal(area * metre / 2d, volume, area * doc.ModelAbsoluteTolerance);
                    string figure = Localization.FormatNumber(volume, LengthUnit.None, Rhino.UI.DistanceDisplayMode.Decimal, doc.ModelDistanceDisplayPrecision, appendUnitSystemName: false);
                    Assert.Equal($"{figure} {length.DisplaySymbol}³", stone.Attributes.GetUserString(nameof(VolumeMassProperties.Volume)));
                    Assert.True(ArchObjects.Definition.State(stone).IsFail);
                });
            }).OnMainThread
            from undone in UndoRecords.Move(doc, -1)
            from restored in IO.lift(() => {
                Assert.Equal(ring, Present(doc));
                Assert.Equal(arch.Ring, State(doc, id).ThrowIfFail().Ring);
                Assert.Equal(7d * metre, ArchDocument.Live(doc, id).Geometry.GetBoundingBox(accurate: true).Max.Y, doc.ModelAbsoluteTolerance);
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
            let arch = extruded ? Stones with { Ring = Stones.Ring.Map(static stone => stone with { CourseHeight = 0.5d, Keystone = true, KeySteps = 1 }) } : Stones
            from ring in ArchObjects.Definition.Add(doc, arch)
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
                Assert.Equal(0.5d, ArchDocument.Live(doc, ring).Geometry.GetBoundingBox(accurate: true).Diagonal.Z, doc.ModelAbsoluteTolerance);
                Assert.InRange(doc.GetUndoRecords().Length - records, 1, 2);
            })
            from undone in UndoRecords.Move(doc, records - doc.GetUndoRecords().Length)
            from returned in IO.lift(() => {
                Assert.Equal((false, true), (Filled(doc, wall, left), Filled(doc, wall, right)));
                Assert.Equal(arch.Ring, State(doc, ring).ThrowIfFail().Ring);
                RhinoHost.PointsClose(new(-5d, 0d, 0d), State(doc, ring).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance);
            })
            select returned));
    }

    [Fact]
    public async Task StonesGoWithAWallMovedAloneAndSoDoesWhatIsPlacedOnThem() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DictionaryCodec<Seq<Placed<int>>> paint = DictionaryCodec.Placed<int>("Paint", version: 1);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from cut in Opened(doc, Stones)
            let stones = Parts(doc, cut.Arch).Order().ToArray()
            from painted in paint.Save(doc, new ObjectTarget.Ids(toSeq(stones)), Seq(new Placed<int>(Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis, 1)))
            from walled in Calls.Accepted(() => doc.Objects.Select(cut.Wall))
            from moved in Calls.Script(doc, "! _Move w0,0,0 w3,0,0")
            from carried in IO.lift(() => {
                Assert.Equal(stones, Parts(doc, cut.Arch).Order());
                RhinoHost.PointsClose(new(-2d, 0d, 0d), State(doc, cut.Arch).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance);
                Assert.All(stones, stone => RhinoHost.PointsClose(new(3d, 0d, 0d),
                    Assert.Single(paint.Read(ArchDocument.Live(doc, stone)).ThrowIfFail().IfNone([])).Origin, doc.ModelAbsoluteTolerance));
            })
            select carried));
    }

    [Fact]
    public async Task AWallCopiedWithOneOfItsTwoArchesKeepsTheHoleOfTheOther() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d first, Point3d second) = (new(0d, 41d, -1d), new(16d, 41d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from cut in Opened(doc, Springings.Semicircle, right: 30d)
            from beside in IO.lift(Springings.Semicircle.Moved(Transform.Translation(16d, 0d, 0d)))
            from other in ArchObjects.Definition.Add(doc, beside)
            from shared in WallOpening.Open(doc, cut.Wall, [other])
            let standing = Present(doc)
            from copied in Commits.Commit(doc, "Copy", ObjectEdits.Transform(doc,
                new ObjectTarget.Ids([cut.Wall, cut.Arch]), Transform.Translation(0d, 40d, 0d), deleteOriginal: false))
            let wall = Present(doc).Filter(id => !standing.Exists(id.Equals) && ArchDocument.Live(doc, id).ObjectType is ObjectType.Brep).Strict()
            from again in WallOpening.Cuts.Update(doc, wall, again: true)
            from kept in IO.lift(() => Assert.Equal((false, false), (Filled(doc, Assert.Single(wall), first), Filled(doc, wall[0], second))))
            select kept));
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
    public async Task TheWallAndItsArchMoveTogetherThroughUndoAndRedo() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d before, Point3d after) = (new(-4.5, 1d, -1d), new(6.5, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from cut in Opened(doc, Springings.Semicircle)
            let records = doc.GetUndoRecords().Length
            from shifted in Commits.Commit(doc, "Shift", ObjectEdits.Transform(doc, new ObjectTarget.Ids([cut.Arch]), Transform.Translation(3d, 0d, 0d)))
            from turned in MainLoop.Turn
            from followed in IO.lift(() =>
                Assert.Equal((true, false, records + 1), (Filled(doc, cut.Wall, before), Filled(doc, cut.Wall, after), doc.GetUndoRecords().Length)))
            from undone in UndoRecords.Move(doc, -1)
            from looked in Calls.Script(doc, "! _SelNone")
            from idle in MainLoop.Turn
            from left in IO.lift(() =>
                Assert.Equal((false, true, 1), (Filled(doc, cut.Wall, before), Filled(doc, cut.Wall, after), doc.GetRedoRecords().Length)))
            from redone in UndoRecords.Move(doc, 1)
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
            from copied in Commits.Commit(doc, "Copy", ObjectEdits.Transform(doc,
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
            from cut in Opened(doc, Springings.Semicircle with { Ring = new ArchRing(1d, 0.5) { Count = 5, Orders = ArchOrder.Recessed(2, 0.1, new ArchOrder()) } })
            from stated in IO.lift(() => {
                Placed<MasonryOpening> opening = Assert.Single(WallOpening.Openings.Read(ArchDocument.Live(doc, cut.Wall)).ThrowIfFail().IfNone([]));
                Assert.Equal(Springings.Semicircle.Length * metres, opening.Value.Span, 1e-9);
                Assert.Equal(Springings.Semicircle.Ends, opening.Value.Ends);
                Assert.Equal(18d * double.Pi, opening.Value.Outline.Area / (metres * metres), 1e-6);
                Assert.Equal((0.5, -0.1), (double.Round(opening.Value.Depth / metres, 9, MidpointRounding.ToEven), double.Round(opening.Value.Units[0].Kind.Projection / metres, 9, MidpointRounding.ToEven)));
                Assert.Equal(Parts(doc, cut.Arch).Count, opening.Value.Units.Map(static unit => unit.Element).Distinct().Count);
                RhinoHost.PointsClose(new(1d, 6d, -0.5), opening.ToModel * new Point3d(metres, 6d * metres, 0.5 * metres), doc.ModelAbsoluteTolerance);
            })
            from restored in WallOpening.For(doc, cut.Arch, restore: true)
            from forgotten in IO.lift(() => Assert.Empty(WallOpening.Openings.Read(ArchDocument.Live(doc, cut.Wall)).ThrowIfFail().IfNone([])))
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
            from freed in IO.lift(() => {
                Assert.Equal(2d, WallOpening.Current(doc, placed, State(doc, placed).ThrowIfFail()).Wall.ToFin().ThrowIfFail().Depth, doc.ModelAbsoluteTolerance);
                Assert.Equal((false, true), (Filled(doc, wall, atOpening), Filled(doc, wall, behindOpening)));
            })
            from restored in WallOpening.For(doc, placed, restore: true)
            from repaired in IO.lift(() => {
                Assert.Equal((true, true), (Filled(doc, wall, atOpening), Filled(doc, wall, behindOpening)));
                Assert.Equal(new[] { wall, placed }.Order(), Present(doc));
            })
            select repaired));
    }

    // --- [REFUSALS]

    [Fact]
    public async Task AnArchOnAParallelWallCannotCutThisWallOrChangeTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Guid wall, Guid arch) = await RhinoHost.RunAsync((
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -22d, 10d, 10d, -20d)))
            let id = doc.Objects.AddBrep(solid)
            from added in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from picked in Calls.Accepted(() => doc.Objects.Select(id))
            select (id, added)).Bracket().OnMainThread);
        await RefusedAsync(doc, Macro.Of(WallOpening.Definition), ArchReason.WallMissed);
        _ = await Expect.FailReasonAsync(IO.lift(() => State(doc, arch)).Bind(standing => WallOpening.Check(doc, ArchDocument.Live(doc, wall), standing)).OnMainThread, ArchReason.WallMissed);
    }

    [Fact]
    public async Task ALineAmongRingsRefusesSeparationWithoutLeavingLooseStonesOrDeletingAnArch() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from line in IO.lift(Springings.Semicircle.Moved(Transform.Translation(15d, 0d, 0d)))
            from ring in IO.lift(Stones.Moved(Transform.Translation(30d, 0d, 0d)))
            from first in ArchObjects.Definition.Add(doc, Stones)
            from middle in ArchObjects.Definition.Add(doc, line)
            from last in ArchObjects.Definition.Add(doc, ring)
            from selected in Calls.Accepted(() => doc.Objects.Select(first) && doc.Objects.Select(middle) && doc.Objects.Select(last))
            select selected).OnMainThread);
        await RefusedAsync(doc, Macro.Of(ArchEditing.Stones, MacroStep.Enter) with { Scripted = true }, ArchReason.Line);
    }
}
