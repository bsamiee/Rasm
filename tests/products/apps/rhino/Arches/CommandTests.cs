using System.Collections.Generic;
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
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.FileIO;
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

    private static Seq<Guid> Present(RhinoDoc doc)
        => [.. doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }).Select(static found => found.Id).Order()];

    private static Seq<Guid> Parts(RhinoDoc doc, Guid arch) => ArchObjects.Definition.ObjectIds(ArchDocument.Live(doc, arch));
    private static Fin<Arch> State(RhinoDoc doc, Guid arch) => ArchObjects.Definition.State(ArchDocument.Live(doc, arch));

    private static Seq<bool> Filled(RhinoDoc doc, Guid wall, params Seq<Point3d> points) {
        GeometryBase geometry = ArchDocument.Live(doc, wall).Geometry;
        using Brep? converted = geometry is Brep ? null : Brep.TryConvertBrep(geometry);
        Brep solid = Assert.IsType<Brep>(converted ?? geometry);
        return points.Map(point => solid.IsPointInside(point, doc.ModelAbsoluteTolerance, strictlyIn: true)).Strict();
    }

    private static IO<double> Metre(RhinoDoc doc)
        => from level in Viewports.With(doc, ViewportTarget.Active, static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
           select LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits);

    private static IO<(Guid Wall, Guid Arch)> Opened(RhinoDoc doc, Arch arch, double right = 10d)
        => from solid in use(() => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, right, 10d, 0d)))
           let wall = doc.Objects.AddBrep(solid)
           from id in ArchObjects.Definition.Add(doc, arch)
           from opened in WallOpening.Open(doc, wall, [id])
           select (wall, id);

    private static IO<Unit> Refused(RhinoDoc doc, Macro macro, ArchReason reason)
        => from before in IO.lift(() => (Objects: Present(doc), Records: ArchDocument.Undone(doc), History: RhinoApp.CommandHistoryWindowText.Length))
           from result in macro.Run(doc).Try().runFin.As()
           from unchanged in IO.lift(() => {
               Expect.FailedReason(result, RhinoReason.Declined);
               Assert.Contains(reason.Message, RhinoApp.CommandHistoryWindowText[before.History..], StringComparison.Ordinal);
               Assert.Equal(before.Objects, Present(doc));
               Assert.Equal(before.Records, ArchDocument.Undone(doc));
           })
           select unchanged;

    // --- [PLACEMENT]

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public Task TheCircularToolbarUsesTheFirstPickAsTheFootOrMiddleAndEndsOnTheSecondPick(bool named, bool centered) {
        static XElement Named(IEnumerable<XElement> rows, string title)
            => Assert.Single(rows, row => string.Equals(row.Element("text")?.Element("locale_1033")?.Value, title, StringComparison.Ordinal));

        Assert.Equal(Conversions.Identified(typeof(ArchesPlugIn).Assembly).ThrowIfFail(), (Guid?)session.File.Root?.Attribute("plug_in_guid"));
        XElement[] toolbars = [.. session.File.Descendants("tool_bar")];
        XElement toolbar = Named(toolbars, nameof(Arches));
        XElement circular = Named(toolbar.Elements("tool_bar_item"), nameof(ArchFamily.Circular));
        Guid flyoutId = (Guid)Assert.Single(circular.Elements("link"));
        XElement flyout = Assert.Single(toolbars, row => (Guid?)row.Attribute("guid") == flyoutId);
        XElement semicircular = Named(flyout.Elements("tool_bar_item"), nameof(ArchType.Semicircular));
        Guid macroId = (Guid)Assert.Single((named ? semicircular : circular).Elements(centered ? "right_macro_id" : "left_macro_id"));
        XElement macro = Assert.Single(session.File.Descendants("macro_item"), row => (Guid?)row.Attribute("guid") == macroId);
        string script = Assert.Single(macro.Elements("script")).Value;
        return RhinoHost.InDocumentAsync(fixtures, doc =>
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
            select removed);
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
    public Task AScriptNamingAnyProfileEndsOnItsLastPickAndSelectsTheArch(string type, double height, bool chosen)
        => RhinoHost.InDocumentAsync(fixtures, doc =>
            from metre in Metre(doc)
            let end = new Point3d(4d * metre, 0d, 0d)
            let top = new Point3d(2d * metre, height * metre, 0d)
            let crown = chosen ? Seq(MacroStep.Of(top)) : []
            let macro = Macro.Of(ArchPlacement.Definition, [MacroStep.Of(ArchPlacement.Type, ArchType.Get(type)), Point3d.Origin, end, .. crown]) with { Scripted = true }
            let command = Command.LookupCommandId(macro.Command, searchForEnglishName: true)
            from drawn in RhinoHost.Observed(RhinoCommands.Ended.In(doc).Choose(args => args.CommandId == command ? Some((args.RunMode, args.CommandResult)) : None), macro.Completed(doc))
            from placed in IO.lift(() => {
                Assert.Equal((RunMode.Scripted, Some(Result.Success)), drawn);
                RhinoObject selected = Assert.Single(doc.Objects);
                Assert.True(selected.IsSelected(checkSubObjects: false) > 0);
                Assert.Equal(ArchType.Get(type), State(doc, selected.Id).ThrowIfFail().Shape.Type);
                Curve line = Assert.IsType<Curve>(selected.Geometry, exactMatch: false);
                RhinoHost.PointsClose(end, line.PointAtEnd, doc.ModelAbsoluteTolerance);
                RhinoHost.PointsClose(top, line.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
            })
            select placed);

    [Fact]
    public Task ReplacingTheSecondPickRecomputesTheTudorLimitsAndARefusalPlacesNoArch()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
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
            select corrected);

    [Theory]
    [InlineData(0.4, 0.1)]
    [InlineData(4d, -0.5)]
    public Task PlacementFitsTheRequestedStoneCountAndAppliesSignedDepthOnce(double span, double depth) {
        const int Count = 50;
        return RhinoHost.InDocumentAsync(fixtures, doc =>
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
                Assert.Equal(double.Min(0d, -depth * metre), stones.Map(static stone => stone.Min.Z).Min(double.PositiveInfinity), doc.ModelAbsoluteTolerance);
                Assert.Equal(double.Max(0d, -depth * metre), stones.Map(static stone => stone.Max.Z).Max(double.NegativeInfinity), doc.ModelAbsoluteTolerance);
            })
            select placed);
    }

    // --- [EDITS]

    [Fact]
    public Task OppositeJambAnglesTypedIntoTheEditOptionSkewTheBackWithoutChangingItsWidth()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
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
                Assert.Equal(-6d * metre, stones.Map(static stone => stone.GetBoundingBox(accurate: true).Min.X).Min(double.PositiveInfinity), doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select measured);

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task SeparatingStonesNumbersTheGroupFromTheLeftAndUndoRestoresTheEditableRing(bool imperial) {
        LengthUnit length = imperial ? LengthUnit.Feet : LengthUnit.Millimeters;
        return RhinoHost.InDocumentAsync(fixtures, doc =>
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
            select restored);
    }

    // --- [WALLS]

    [Fact]
    public Task OpeningAndClosingAWallEachUndoItsLinksAndItsGeometryTogether()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
            from cut in Opened(doc, Springings.Semicircle)
            let inside = new Point3d(0d, 1d, -1d)
            from closed in WallOpening.Cuts.Close(doc, cut.Wall)
            from restored in UndoRecords.Move(doc, -1)
            from linked in IO.lift(() => {
                Assert.False(Assert.Single(Filled(doc, cut.Wall, inside)));
                Assert.Equal(cut.Wall, Assert.Single(State(doc, cut.Arch).ThrowIfFail().Walls));
                Assert.True(WallOpening.Cuts.Whole(ArchDocument.Live(doc, cut.Wall)).IsSome);
            }).OnMainThread
            from undone in UndoRecords.Move(doc, -1)
            from original in IO.lift(() => {
                Assert.True(Assert.Single(Filled(doc, cut.Wall, inside)));
                Assert.Empty(State(doc, cut.Arch).ThrowIfFail().Walls);
                Assert.True(WallOpening.Cuts.Whole(ArchDocument.Live(doc, cut.Wall)).IsNone);
            }).OnMainThread
            select original);

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task AWallIsCutInPlaceAndCutAgainWhenRhinoMovesItsRingAndUndoReturnsBoth(bool extruded) {
        BoundingBox box = new(-10d, -1d, -2d, 10d, 10d, 0d);
        (Point3d left, Point3d right) = (new(-5.5, 1d, -1.75), new(7.5, 1d, -1.75));
        return RhinoHost.InDocumentAsync(fixtures, doc =>
            from solid in use<GeometryBase>(() => extruded ? Extrusion.CreateBoxExtrusion(new Box(box), cap: true) : Brep.CreateFromBox(box))
            let wall = doc.Objects.Add(solid)
            let arch = extruded ? Stones with { Ring = Stones.Ring.Map(static stone => stone with { CourseHeight = 0.5d, Keystone = true, KeySteps = 1 }) } : Stones
            from ring in ArchObjects.Definition.Add(doc, arch)
            from picked in Calls.Accepted(() => doc.Objects.Select(wall))
            from opened in Macro.Of(WallOpening.Definition).Run(doc)
            from cut in IO.lift(() => {
                Assert.Equal(wall.Cons(Parts(doc, ring)).Order(), Present(doc));
                Assert.Equal(2d, WallOpening.Current(doc, ring, State(doc, ring).ThrowIfFail()).Wall.ToFin().ThrowIfFail().Depth, doc.ModelAbsoluteTolerance);
                Assert.Equal([false, true], Filled(doc, wall, left, right));
            })
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from selected in Calls.Accepted(() => doc.Objects.Select(Parts(doc, ring)) is 5)
            let records = doc.GetUndoRecords().Length
            from moved in Calls.Script(doc, "! _Move w0,0,0 w2,0,0")
            from recut in IO.lift(() => {
                Assert.Equal([true, false], Filled(doc, wall, left, right));
                Assert.Equal(0.5d, ArchDocument.Live(doc, ring).Geometry.GetBoundingBox(accurate: true).Diagonal.Z, doc.ModelAbsoluteTolerance);
                Assert.InRange(doc.GetUndoRecords().Length - records, 1, 2);
            })
            from undone in UndoRecords.Move(doc, records - doc.GetUndoRecords().Length)
            from returned in IO.lift(() => {
                Assert.Equal([false, true], Filled(doc, wall, left, right));
                Assert.Equal(arch.Ring, State(doc, ring).ThrowIfFail().Ring);
                RhinoHost.PointsClose(new(-5d, 0d, 0d), State(doc, ring).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance);
            })
            select returned);
    }

    [Fact]
    public async Task StonesGoWithAWallMovedAloneAndSoDoesWhatIsPlacedOnThem() {
        string path = await fixtures.PathAsync("Wall.3dm");
        DictionaryCodec<Seq<Placed<int>>> paint = DictionaryCodec.Placements<int>("Paint", version: 1);
        Placed<WallCourses> courses = new(new(-4d, 0.125, 0d), Vector3d.XAxis, 0.25 * Vector3d.YAxis, Vector3d.ZAxis, WallCourses.Create(4));
        await RhinoHost.InDocumentAsync(fixtures, doc =>
            from cut in Opened(doc, Stones)
            from lined in DictionaryCodec.Placements<WallCourses>().Save(doc, new ObjectTarget.Ids([cut.Wall]), [courses])
            let stones = Parts(doc, cut.Arch).Order().ToArray()
            let addresses = stones.ToDictionary(static id => id, id => Stone(ArchDocument.Live(doc, id).Attributes))
            from painted in paint.Save(doc, new ObjectTarget.Ids(toSeq(stones)), Seq(new Placed<int>(Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis, 1)))
            from walled in Calls.Accepted(() => doc.Objects.Select(cut.Wall))
            from moved in Calls.Script(doc, "! _Move w0,0,0 w3,0,0")
            from written in RhinoHost.Write(doc, path)
            from carried in IO.lift(() => {
                using File3dm file = Assert.IsType<File3dm>(File3dm.Read(path));
                ObjectAttributes Saved(Guid id) => Assert.IsType<File3dmObject>(file.Objects.FindId(id)).Attributes;
                Placed<MasonryOpening> opening = Assert.Single(Saved(cut.Wall).Placements<MasonryOpening>().ThrowIfFail());
                RhinoHost.PointsClose(new(3d, 0d, 0d), opening.Origin, doc.ModelAbsoluteTolerance);
                Placed<WallCourses> saved = Assert.Single(Saved(cut.Wall).Placements<WallCourses>().ThrowIfFail());
                Assert.Equal(courses with { Origin = new Point3d(-1d, 0.125, 0d) }, saved);
                Assert.Equal(saved, Assert.Single(ArchDocument.Live(doc, cut.Wall).Placements<WallCourses>().ThrowIfFail()));
                Assert.Equal(Seq(0.125, 0.375, 0.625, 0.875, 1.125), (Springings.InMetres(Stones) with { CoursesOnWall = [saved] }).CourseMarks);
                Assert.Equal(opening.Value.Units.Select(static unit => unit.Address).OrderBy(static address => address.Place),
                    addresses.Values.OrderBy(static address => address.Place));
                Assert.Equal(stones, Parts(doc, cut.Arch).Order());
                RhinoHost.PointsClose(new(-2d, 0d, 0d), State(doc, cut.Arch).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance);
                Assert.All(stones, stone => {
                    Assert.Equal(addresses[stone], Stone(Saved(stone)));
                    Assert.Equal(addresses[stone], Stone(ArchDocument.Live(doc, stone).Attributes));
                    Placed<int> live = Assert.Single(paint.Read(ArchDocument.Live(doc, stone)).ThrowIfFail().IfNone([]));
                    RhinoHost.PointsClose(new(3d, 0d, 0d), live.Origin, doc.ModelAbsoluteTolerance);
                    Assert.Equal(live, Assert.Single(paint.Read(Saved(stone)).ThrowIfFail().IfNone([])));
                });
            })
            select carried);

        static UnitAddress Stone(ObjectAttributes attributes) {
            ArchivableDictionary data = attributes.AttachedDictionary.Required<ArchivableDictionary>(nameof(Stone)).ThrowIfFail();
            return new UnitAddress(data.Required<int>(nameof(UnitAddress.Place)).ThrowIfFail(),
                data.Required<int>(nameof(UnitAddress.Course)).ThrowIfFail(), data.Required<int>(nameof(UnitAddress.Layer)).ThrowIfFail());
        }
    }

    [Fact]
    public Task AWallCopiedWithOneOfItsTwoArchesKeepsTheHoleOfTheOther() {
        (Point3d first, Point3d second) = (new(0d, 41d, -1d), new(16d, 41d, -1d));
        return RhinoHost.InDocumentAsync(fixtures, doc =>
            from cut in Opened(doc, Springings.Semicircle, right: 30d)
            from beside in IO.lift(Springings.Semicircle.Moved(Transform.Translation(16d, 0d, 0d)))
            from other in ArchObjects.Definition.Add(doc, beside)
            from shared in WallOpening.Open(doc, cut.Wall, [other])
            let standing = Present(doc)
            from copied in Commits.Commit(doc, "Copy", ObjectEdits.Transform(doc,
                new ObjectTarget.Ids([cut.Wall, cut.Arch]), Transform.Translation(0d, 40d, 0d), deleteOriginal: false))
            let wall = Present(doc).Filter(id => !standing.Exists(id.Equals) && ArchDocument.Live(doc, id).ObjectType is ObjectType.Brep).Strict()
            from again in WallOpening.Cuts.Update(doc, wall, again: true)
            from kept in IO.lift(() => Assert.Equal([false, false], Filled(doc, Assert.Single(wall), first, second)))
            select kept);
    }

    [Fact]
    public Task ACrownPulledDownFillsTheWallAboveItInTheSameUndoStep() {
        Point3d crown = new(0d, 4d, -1d);
        return RhinoHost.InDocumentAsync(fixtures, doc =>
            from metres in IO.lift(() => LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters))
            from cut in Opened(doc, Springings.Semicircle)
            from selected in Calls.Accepted(() => doc.Objects.Select(cut.Arch))
            let records = doc.GetUndoRecords().Length
            from pulled in ArchDocument.Pulled(doc, cut.Arch, ArchParameters.Rise, 5d * metres, 3d * metres)
            from lowered in IO.lift(() => Assert.Equal((true, records + 1), (Assert.Single(Filled(doc, cut.Wall, crown)), doc.GetUndoRecords().Length)))
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => {
                Assert.False(Assert.Single(Filled(doc, cut.Wall, crown)));
                Assert.Equal(5d, State(doc, cut.Arch).ThrowIfFail().Rise, doc.ModelAbsoluteTolerance);
            })
            select returned);
    }

    [Fact]
    public Task TheWallAndItsArchMoveTogetherThroughUndoAndRedo() {
        (Point3d before, Point3d after) = (new(-4.5, 1d, -1d), new(6.5, 1d, -1d));
        Seq<bool> original = [false, true];
        Seq<bool> moved = [true, false];
        return RhinoHost.InDocumentAsync(fixtures, doc =>
            from cut in Opened(doc, Springings.Semicircle)
            let records = doc.GetUndoRecords().Length
            from shifted in Commits.Commit(doc, "Shift", ObjectEdits.Transform(doc, new ObjectTarget.Ids([cut.Arch]), Transform.Translation(3d, 0d, 0d)))
            from turned in MainLoop.Turn
            from followed in IO.lift(() =>
                Assert.Equal((moved, records + 1), (Filled(doc, cut.Wall, before, after), doc.GetUndoRecords().Length)))
            from undone in UndoRecords.Move(doc, -1)
            from looked in Calls.Script(doc, "! _SelNone")
            from idle in MainLoop.Turn
            from left in IO.lift(() =>
                Assert.Equal((original, 1), (Filled(doc, cut.Wall, before, after), doc.GetRedoRecords().Length)))
            from redone in UndoRecords.Move(doc, 1)
            from agreed in IO.lift(() => Assert.Equal(moved, Filled(doc, cut.Wall, before, after)))
            select agreed);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public Task AnArchDeletedOutOfItsRowIsPutBackAndTheWallKeepsBothOpeningsUntilItIsRestored(int bay) {
        (Point3d first, Point3d second) = (new(3d, 1d, -1d), new(15d, 1d, -1d));
        return RhinoHost.InDocumentAsync(fixtures, doc =>
            from row in IO.lift(Springings.Semicircle.Rowed(new Arcade(2) { Piers = [2d] }))
            from cut in Opened(doc, row, right: 22d)
            let parts = Parts(doc, cut.Arch)
            from chosen in Calls.Accepted(() => doc.Objects.Select(parts[bay]))
            from deleted in Calls.Script(doc, "! _Delete")
            from returned in IO.lift(() => Assert.Equal(parts.Order(), Parts(doc, cut.Arch).Order()))
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from walled in Calls.Accepted(() => doc.Objects.Select(cut.Wall))
            from moved in Calls.Script(doc, "! _Move w0,0,0 w3,0,0")
            from kept in IO.lift(() => Assert.Equal([false, false], Filled(doc, cut.Wall, first, second)))
            from freed in IO.lift(doc.Objects.UnselectAll)
            from restored in (Macro.Of(WallOpening.Definition, MacroStep.Word("Restore"), MacroStep.Of(cut.Wall)) with { Scripted = true }).Run(doc)
            from whole in IO.lift(() => Assert.Equal([true, true], Filled(doc, cut.Wall, first, second)))
            select whole);
    }

    [Fact]
    public Task AStoneArchCopiedAlongItsWallCutsASecondOpeningInTheSameUndoStep() {
        (Point3d first, Point3d second) = (new(0d, 1d, -1d), new(16d, 1d, -1d));
        return RhinoHost.InDocumentAsync(fixtures, doc =>
            from cut in Opened(doc, Stones, right: 30d)
            let standing = Present(doc)
            let records = doc.GetUndoRecords().Length
            from copied in Commits.Commit(doc, "Copy", ObjectEdits.Transform(doc,
                new ObjectTarget.Ids(Parts(doc, cut.Arch)), Transform.Translation(16d, 0d, 0d), deleteOriginal: false))
            from arches in ArchObjects.Definition.FindAll(doc)
            from doubled in IO.lift(() => {
                Assert.Equal((2, records + 1), (arches.Count, doc.GetUndoRecords().Length));
                Assert.Equal([false, false], Filled(doc, cut.Wall, first, second));
            })
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => {
                Assert.Equal(standing, Present(doc));
                Assert.Equal([false, true], Filled(doc, cut.Wall, first, second));
            })
            select returned);
    }

    [Fact]
    public Task ACutWallStatesItsStonesInMetersAndForgetsThemWithTheOpening()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
            from metres in IO.lift(() => LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters))
            from cut in Opened(doc, Springings.Semicircle with { Ring = new ArchRing(1d, 0.5) { Count = 5, Orders = ArchOrder.Recessed(2, 0.1, new ArchOrder()) } })
            from stated in IO.lift(() => {
                Placed<MasonryOpening> opening = Assert.Single(ArchDocument.Live(doc, cut.Wall).Placements<MasonryOpening>().ThrowIfFail());
                Assert.Equal(Springings.Semicircle.Length * metres, opening.Value.Span, 1e-9);
                Assert.Equal(Springings.Semicircle.Ends, opening.Value.Ends);
                Assert.Equal(18d * double.Pi, opening.Value.Outline.Area / (metres * metres), 1e-6);
                Assert.Equal((0.5, -0.1), (double.Round(opening.Value.Depth / metres, 9, MidpointRounding.ToEven), double.Round(opening.Value.Units[0].Kind.Projection / metres, 9, MidpointRounding.ToEven)));
                Assert.Equal(Parts(doc, cut.Arch).Count, opening.Value.Units.Map(static unit => unit.Element).Distinct().Count);
                RhinoHost.PointsClose(new(1d, 6d, -0.5), opening.ToModel * new Point3d(metres, 6d * metres, 0.5 * metres), doc.ModelAbsoluteTolerance);
            })
            from restored in WallOpening.For(doc, cut.Arch, restore: true)
            from forgotten in IO.lift(() => Assert.Empty(ArchDocument.Live(doc, cut.Wall).Placements<MasonryOpening>().ThrowIfFail()))
            select forgotten);

    [Fact]
    public Task AWallOpeningCutsOnlyTheLeafTouchingTheArchAndRestoreRecoversBothLeaves() {
        (Point3d atOpening, Point3d behindOpening) = (new(0d, 1d, -1d), new(0d, 1d, -11d));
        return RhinoHost.InDocumentAsync(fixtures, doc =>
            from front in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)))
            from back in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -12d, 10d, 10d, -10d)))
            from assembled in IO.lift(() => front.Append(back))
            let wall = doc.Objects.AddBrep(front)
            from placed in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall))
            from cut in Macro.Of(WallOpening.Definition).Run(doc)
            from freed in IO.lift(() => {
                Assert.Equal(2d, WallOpening.Current(doc, placed, State(doc, placed).ThrowIfFail()).Wall.ToFin().ThrowIfFail().Depth, doc.ModelAbsoluteTolerance);
                Assert.Equal([false, true], Filled(doc, wall, atOpening, behindOpening));
            })
            from restored in WallOpening.For(doc, placed, restore: true)
            from repaired in IO.lift(() => {
                Assert.Equal([true, true], Filled(doc, wall, atOpening, behindOpening));
                Assert.Equal(new[] { wall, placed }.Order(), Present(doc));
            })
            select repaired);
    }

    // --- [REFUSALS]

    [Fact]
    public Task AnArchOnAParallelWallCannotCutThisWallOrChangeTheDocument()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -22d, 10d, 10d, -20d)))
            from wall in IO.lift(() => doc.Objects.AddBrep(solid))
            from arch in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from picked in Calls.Accepted(() => doc.Objects.Select(wall))
            from refused in Refused(doc, Macro.Of(WallOpening.Definition), ArchReason.WallMissed)
            from standing in IO.lift(State(doc, arch))
            from result in WallOpening.Check(doc, ArchDocument.Live(doc, wall), standing).Try().runFin.As()
            select ignore(Expect.FailedReason(result, ArchReason.WallMissed)));

    [Fact]
    public Task ALineAmongRingsRefusesSeparationWithoutLeavingLooseStonesOrDeletingAnArch()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
            from line in IO.lift(Springings.Semicircle.Moved(Transform.Translation(15d, 0d, 0d)))
            from ring in IO.lift(Stones.Moved(Transform.Translation(30d, 0d, 0d)))
            from first in ArchObjects.Definition.Add(doc, Stones)
            from middle in ArchObjects.Definition.Add(doc, line)
            from last in ArchObjects.Definition.Add(doc, ring)
            from selected in Calls.Accepted(() => doc.Objects.Select(first) && doc.Objects.Select(middle) && doc.Objects.Select(last))
            from refused in Refused(doc, Macro.Of(ArchEditing.Stones, MacroStep.Enter) with { Scripted = true }, ArchReason.Line)
            select refused);
}
