using System.Globalization;
using System.Xml.Linq;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Walls;
using Rasm.Editing;
using Rasm.Masonry;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.UI;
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

    private static RhinoObject Live(RhinoDoc doc, Guid id) => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false);

    private static T Solid<T>(RhinoDoc doc, Guid wall, Func<Brep, T> read) {
        using Brep solid = Brep.TryConvertBrep(Live(doc, wall).Geometry);
        return read(solid);
    }

    private static bool Filled(RhinoDoc doc, Guid wall, Point3d at)
        => Solid(doc, wall, solid => solid.IsPointInside(at, doc.ModelAbsoluteTolerance, strictlyIn: true));

    private static Seq<Guid> Present(RhinoDoc doc)
        => toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }).Select(static found => found.Id).Order());

    private static Task<Result> CompletedAsync(RhinoDoc doc, Macro macro)
        => RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Observed(
            HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler)
                .Choose(ended => ended.DocumentRuntimeSerialNumber == doc.RuntimeSerialNumber && string.Equals(ended.CommandEnglishName, macro.Command, StringComparison.Ordinal)
                    ? Some(ended.CommandResult) : None),
            macro.Run(doc) | @catch(static error => error.HasReason(RhinoReason.Declined), static _ => unitIO))));

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task TheCircularToolbarUsesTheFirstPickAsTheFootOrMiddleAndEndsOnTheSecondPick(bool named, bool centered) {
        XElement[] toolbars = [.. session.File.Descendants("tool_bar")];
        XElement toolbar = Assert.Single(toolbars, static row => string.Equals(row.Element("text")?.Value, nameof(Arches), StringComparison.Ordinal));
        XElement circular = Assert.Single(toolbar.Elements("tool_bar_item"),
            static row => string.Equals(row.Element("text")?.Value, nameof(ArchFamily.Circular), StringComparison.Ordinal));
        Guid flyoutId = (Guid)Assert.Single(circular.Elements("link"));
        XElement flyout = Assert.Single(toolbars, row => (Guid?)row.Attribute("guid") == flyoutId);
        XElement semicircular = Assert.Single(flyout.Elements("tool_bar_item"),
            static row => string.Equals(row.Element("text")?.Value, nameof(ArchType.Semicircular), StringComparison.Ordinal));
        Guid macroId = (Guid)Assert.Single((named ? semicircular : circular).Elements(centered ? "right_macro_id" : "left_macro_id"));
        XElement macro = Assert.Single(session.File.Descendants("macro_item"), row => (Guid?)row.Attribute("guid") == macroId);
        string script = Assert.Single(macro.Elements("script")).Value;
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);

        await RhinoHost.RunAsync(RhinoHost.Native(
            from oriented in Viewports.With(doc, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let span = new Line(new Point3d(-3d * metre, metre, 0d), new Point3d(7d * metre, metre, 0d))
            let start = centered ? span.PointAt(0.5) : span.From
            let invocation = string.Create(CultureInfo.InvariantCulture, $"{script} _{nameof(PlacementSession.Plane)}=_{nameof(ArchPlane.CPlane)} {start} {span.To}")
            from drawn in Calls.Script(doc, invocation)
            from placed in IO.lift(() => {
                RhinoObject selected = Assert.Single(doc.Objects);
                Assert.True(selected.IsSelected(checkSubObjects: false) > 0);
                Curve curve = Assert.IsType<Curve>(selected.Geometry, exactMatch: false);
                RhinoHost.PointsClose(span.From, curve.PointAtStart, doc.ModelAbsoluteTolerance);
                RhinoHost.PointsClose(span.To, curve.PointAtEnd, doc.ModelAbsoluteTolerance);
                RhinoHost.PointsClose(new Point3d(2d * metre, 6d * metre, 0d), curve.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
                Assert.Contains(nameof(ArchFamily.Circular), Assert.Single(doc.GetUndoRecords()).Description, StringComparison.OrdinalIgnoreCase);
                return selected.Id;
            }).OnMainThread
            from undone in UndoRecords.Move(doc, -1)
            from removed in IO.lift(() => Assert.Null(doc.Objects.FindId(placed))).OnMainThread
            select removed));
    }

    public static TheoryData<string, double, bool> Placements
        => new(ProfilesTests.Proportions.Select(static row => {
            (string key, double proportion) = row.Data;
            ArchType type = ArchType.Get(key);
            return (key, 4d * proportion, type.Own.IsSome);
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
            from oriented in Viewports.With(doc, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let end = new Point3d(4d * metre, 0d, 0d)
            let top = new Point3d(2d * metre, height * metre, 0d)
            let crown = chosen ? string.Create(CultureInfo.InvariantCulture, $" {top}") : ""
            let script = string.Create(CultureInfo.InvariantCulture, $"_-{ArchPlacement.Definition.EnglishName} _{nameof(PlacementSession.Type)}=_{type} 0,0,0 {end}{crown}")
            from drawn in Calls.Script(doc, script)
            from selected in IO.lift(() => Assert.Single(doc.Objects))
            from arch in IO.lift(ArchObjects.Definition.State(selected))
            from placed in IO.lift(() => {
                Assert.True(selected.IsSelected(checkSubObjects: false) > 0);
                Assert.Equal(ArchType.Get(type), arch.Shape.Type);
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
            from oriented in Viewports.With(doc, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let command = Macro.Of(ArchPlacement.Definition,
                MacroStep.Of(ArchPlacement.Type, ArchType.Tudor)) with { Scripted = true, Entry = MacroEntry.Input }
            let picks = string.Create(CultureInfo.InvariantCulture, $"{command.Text.ThrowIfFail()} 0,0,0 {5d * metre},0,0 _Undo {4d * metre},0,0")
            from refused in Calls.Script(doc, string.Create(CultureInfo.InvariantCulture, $"{picks} {2d * metre}"))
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
            from oriented in Viewports.With(doc, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let command = Macro.Of(ArchPlacement.Definition,
                MacroStep.Of(ArchPlacement.Type, ArchType.Semicircular),
                MacroStep.Of(nameof(PlacementSession.Stones), value: true),
                MacroStep.Of(nameof(ArchParameters.StoneCount), (double)Count),
                MacroStep.Of(nameof(ArchRing.Depth), depth * metre)) with { Scripted = true, Entry = MacroEntry.Input }
            let history = RhinoApp.CommandHistoryWindowText.Length
            let script = string.Create(CultureInfo.InvariantCulture, $"{command.Text.ThrowIfFail()} 0,0,0 {span * metre},0,0")
            from drawn in Calls.Script(doc, script)
            from placed in IO.lift(() => {
                Seq<BoundingBox> stones = toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings())).Map(static stone => Assert.IsType<Brep>(stone.Geometry).GetBoundingBox(accurate: true)).Strict();
                int fits = (int)double.Floor(span * double.Pi / 0.1);
                Assert.Equal(int.Min(Count, fits), stones.Count);
                Assert.Equal(Count > fits, RhinoApp.CommandHistoryWindowText[history..].Contains(MasonryReason.StonesThin.Message, StringComparison.Ordinal));
                BoundingBox bounds = stones.Fold(BoundingBox.Empty, static (whole, stone) => BoundingBox.Union(whole, stone));
                Assert.Equal(double.Min(0d, -depth * metre), bounds.Min.Z, doc.ModelAbsoluteTolerance);
                Assert.Equal(double.Max(0d, -depth * metre), bounds.Max.Z, doc.ModelAbsoluteTolerance);
            })
            select placed));
    }

    [Fact]
    public async Task ANameTypedInAScriptOffersItsRiseAtTheCrownAndEnterTakesIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        const string Name = "panj-o-haft tond";
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from drawn in (Macro.Of(ArchPlacement.Definition, MacroStep.Of(nameof(ArchParameters.Name), Name),
                MacroStep.Of(Point3d.Origin), MacroStep.Of(new Point3d(4d * metre, 0d, 0d)), MacroStep.Enter) with { Scripted = true }).Run(doc)
            from placed in ArchObjects.Definition.FindAll(doc)
            from standing in IO.lift(() => {
                ArchShape shape = Assert.Single(placed).State.Shape;
                Assert.Equal(ArchType.PanjOHaft, shape.Type);
                Assert.Equal(ArchName.Search(Name)[0].Shape.Rise, shape.Rise, 1e-9);
            })
            select standing));
    }

    [Fact]
    public async Task AScriptLaysTwoRingsOfWholeBricksWithTheInnerOneSetBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from drawn in (Macro.Of(ArchPlacement.Definition,
                MacroStep.Of(nameof(PlacementSession.Stones), value: true),
                MacroStep.Of(nameof(ArchParameters.Rings), 2d), MacroStep.Of(nameof(ArchParameters.RingStep), 0.1 * metre),
                MacroStep.Of(nameof(ArchParameters.WholeBricks), value: true),
                Point3d.Origin, new Point3d(4d * metre, 0d, 0d)) with { Scripted = true }).Run(doc)
            from placed in ArchObjects.Definition.FindAll(doc)
            from laid in IO.lift(() => {
                ArchRing ring = Assert.Single(placed).State.Ring.ToFin().ThrowIfFail();
                Assert.Equal((2, true), (ring.Rings, ring.Rough));
                Assert.Equal(0.1 * metre, ring.Step, doc.ModelAbsoluteTolerance);
            })
            select laid));
    }

    [Fact]
    public async Task OppositeJambAnglesTypedIntoTheEditOptionSkewTheBackWithoutChangingItsWidth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from span in IO.lift(ArchSpan.Validated(new Point3d(-5d * metre, 0d, 0d), new Point3d(5d * metre, 0d, 0d), Vector3d.ZAxis))
            let arch = new Arch(ArchShape.First(ArchType.Semicircular), span) { Ring = Some(new ArchRing(metre, 2d * metre) { Count = 5 }) }
            from id in ArchObjects.Definition.Add(doc, arch)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            let edit = Macro.Of(ArchPlacement.Definition, s_edit, MacroStep.Of(nameof(ArchRing.LeftJamb), -45d),
                MacroStep.Of(nameof(ArchRing.RightJamb), 45d), MacroStep.Enter) with { Scripted = true, Entry = MacroEntry.Input }
            from edited in edit.Run(doc)
            from measured in IO.lift(() => {
                Seq<Brep> stones = ArchObjects.Definition.ObjectIds(Live(doc, id)).Map(stone => Assert.IsType<Brep>(Live(doc, stone).Geometry)).Strict();
                BoundingBox back = new(stones.SelectMany(static stone => stone.Vertices).Select(static vertex => vertex.Location)
                    .Where(point => double.Abs(point.Z + 2d * metre) <= doc.ModelAbsoluteTolerance));
                Assert.Equal(-4d * metre, back.Min.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(8d * metre, back.Max.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(-6d * metre, stones.Min(static stone => stone.GetBoundingBox(accurate: true).Min.X), doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select measured));
    }

    [Fact]
    public async Task AScriptAltersTheSecondArchOfARowAloneAndOneUndoMatchesItAgain() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from span in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            from row in IO.lift(new Arch(ArchShape.First(ArchType.Semicircular), span).Rowed(new Arcade(3) { Piers = [metre] }))
            from id in ArchObjects.Definition.Add(doc, row)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            from edited in (Macro.Of(ArchPlacement.Definition, s_edit, MacroStep.Word("OneArch"), 2d,
                MacroStep.Of(ArchPlacement.Type, ArchType.Segmental), MacroStep.Enter, MacroStep.Enter) with { Scripted = true, Entry = MacroEntry.Input }).Run(doc)
            from altered in IO.lift(() => ArchObjects.Definition.State(Live(doc, id)))
            from alone in IO.lift(() =>
                Assert.Equal([ArchType.Semicircular, ArchType.Segmental, ArchType.Semicircular], altered.Stood.Map(static bay => bay.Shape.Type)))
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => ArchObjects.Definition.State(Live(doc, id)))
            from matched in IO.lift(() => Assert.True(returned.Coincides(row, doc.ModelAbsoluteTolerance)))
            select matched));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AWallIsCutInPlaceAndCutAgainWhenRhinoMovesItsRingAndUndoReturnsBoth(bool extruded) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Arch arch = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d), Vector3d.ZAxis)) {
            Ring = Some(new ArchRing(1d, 0.5) { Count = 5 }),
        };
        (Point3d left, Point3d right) = (new(-5.5, 1d, -1.75), new(7.5, 1d, -1.75));
        await RhinoHost.RunAsync(RhinoHost.Native(
            let box = new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)
            from solid in use<GeometryBase>(() => extruded ? Extrusion.CreateBoxExtrusion(new Box(box), cap: true) : Brep.CreateFromBox(box))
            let wall = doc.Objects.Add(solid)
            from ring in ArchObjects.Definition.Add(doc, arch)
            from picked in Calls.Accepted(() => doc.Objects.Select(wall))
            from opened in Macro.Of(WallOpening.Definition).Run(doc)
            from standing in IO.lift(() => ArchObjects.Definition.State(Live(doc, ring)))
            from cut in IO.lift(() => {
                Assert.Equal(wall.Cons(ArchObjects.Definition.ObjectIds(Live(doc, ring))).Order(), Present(doc));
                Assert.Equal(2d, WallOpening.Current(doc, ring, standing).Wall.ToFin().ThrowIfFail().Depth, doc.ModelAbsoluteTolerance);
                Assert.Equal((false, true), (Filled(doc, wall, left), Filled(doc, wall, right)));
            })
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from selected in Calls.Accepted(() => doc.Objects.Select(ArchObjects.Definition.ObjectIds(Live(doc, ring))) is 5)
            let records = doc.GetUndoRecords().Length
            from moved in Calls.Script(doc, "! _Move w0,0,0 w2,0,0")
            from recut in IO.lift(() => {
                Assert.Equal((true, false), (Filled(doc, wall, left), Filled(doc, wall, right)));
                Assert.Equal(0.5d, Live(doc, ring).Geometry.GetBoundingBox(accurate: true).Diagonal.Z, doc.ModelAbsoluteTolerance);
                Assert.InRange(doc.GetUndoRecords().Length - records, 1, 2);
            })
            from undone in UndoRecords.Move(doc, records - doc.GetUndoRecords().Length)
            from returned in IO.lift(() => {
                Assert.Equal((false, true), (Filled(doc, wall, left), Filled(doc, wall, right)));
                Assert.Equal(-6d, ArchObjects.Definition.ObjectIds(Live(doc, ring)).Min(stone => Live(doc, stone).Geometry.GetBoundingBox(accurate: true).Min.X), doc.ModelAbsoluteTolerance);
            })
            select returned));
    }

    [Fact]
    public async Task AMovedWallTakesItsArchAlongOnceAndIsWholeAgainWhenTheArchIsDeleted() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d before, Point3d after) = (new(-4.5, 1d, -1d), new(6.5, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)))
            let wall = doc.Objects.AddBrep(solid)
            from arch in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from opened in WallOpening.Open(doc, wall, [arch])
            from walled in Calls.Accepted(() => doc.Objects.Select(wall))
            from moved in Calls.Script(doc, "! _Move w0,0,0 w3,0,0")
            from carried in IO.lift(() => {
                RhinoHost.PointsClose(new(-2d, 0d, 0d), ArchObjects.Definition.State(Live(doc, arch)).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance);
                Assert.Equal((true, false), (Filled(doc, wall, before), Filled(doc, wall, after)));
            })
            from together in Calls.Accepted(() => doc.Objects.Select(wall) && doc.Objects.Select(arch))
            from pair in Calls.Script(doc, "! _Move w0,0,0 w1,0,0")
            from once in IO.lift(() =>
                RhinoHost.PointsClose(new(-1d, 0d, 0d), ArchObjects.Definition.State(Live(doc, arch)).ThrowIfFail().Span.Start, doc.ModelAbsoluteTolerance))
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from chosen in Calls.Accepted(() => doc.Objects.Select(arch))
            let records = doc.GetUndoRecords().Length
            from deleted in Calls.Script(doc, "! _Delete")
            from whole in IO.lift(() => {
                Assert.Equal([wall], Present(doc));
                Assert.Equal(solid.GetVolume(), Solid(doc, wall, static whole => whole.GetVolume()), doc.ModelAbsoluteTolerance);
            })
            from undone in UndoRecords.Move(doc, records - doc.GetUndoRecords().Length)
            from returned in IO.lift(() => {
                Assert.Equal(new[] { wall, arch }.Order(), Present(doc));
                Assert.False(Filled(doc, wall, after));
            })
            select returned));
    }

    [Fact]
    public async Task ACrownPulledDownFillsTheWallAboveItInTheSameUndoStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Point3d crown = new(0d, 4d, -1d);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metres in IO.lift(() => LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters))
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)))
            let wall = doc.Objects.AddBrep(solid)
            from arch in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from opened in WallOpening.Open(doc, wall, [arch])
            from selected in Calls.Accepted(() => doc.Objects.Select(arch))
            from store in Scopes.Acquired(Rasm.Editing.Store.Open(ArchState.Selected(doc, Some(arch)), RhinoQuantities.Of(doc)))
            from opening in store.Now
            let records = doc.GetUndoRecords().Length
            let rise = ArchParameters.Rise.In(opening)
            from begun in rise.Write(EditPhase.Begin, 5d * metres)
            from pulled in rise.Write(EditPhase.Commit, 3d * metres)
            from lowered in IO.lift(() => {
                Assert.True(Filled(doc, wall, crown));
                Assert.Equal(records + 1, doc.GetUndoRecords().Length);
            })
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => {
                Assert.False(Filled(doc, wall, crown));
                Assert.Equal(5d, Live(doc, arch).Geometry.GetBoundingBox(accurate: true).Max.Y, doc.ModelAbsoluteTolerance);
            })
            select returned));
    }

    [Fact]
    public async Task UndoingTheWallStepAloneIsLeftToRedoAndMadeGoodAtTheNextChangeOfTheModel() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d before, Point3d after) = (new(-4.5, 1d, -1d), new(6.5, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)))
            let wall = doc.Objects.AddBrep(solid)
            from arch in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from opened in WallOpening.Open(doc, wall, [arch])
            let records = doc.GetUndoRecords().Length
            from shifted in Commits.Commit(doc, "Shift", ObjectEdits.Transform(doc, new ObjectTarget.Ids([arch]), Transform.Translation(3d, 0d, 0d)))
            from turned in MainLoop.Turn
            from followed in IO.lift(() => {
                Assert.Equal((true, false), (Filled(doc, wall, before), Filled(doc, wall, after)));
                Assert.Equal(records + 2, doc.GetUndoRecords().Length);
            })
            from undone in UndoRecords.Move(doc, -1)
            from looked in Calls.Script(doc, "! _SelNone")
            from idle in MainLoop.Turn
            from left in IO.lift(() => {
                Assert.Equal((false, true), (Filled(doc, wall, before), Filled(doc, wall, after)));
                Assert.Single(doc.GetRedoRecords());
            })
            from drawn in Calls.Script(doc, "! _Point w0,50,0")
            from agreed in IO.lift(() => Assert.Equal((true, false), (Filled(doc, wall, before), Filled(doc, wall, after))))
            select agreed));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public async Task AnArchDeletedOutOfItsRowIsPutBackAndTheWallKeepsBothOpeningsUntilItIsRestored(int bay) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d first, Point3d second) = (new(3d, 1d, -1d), new(15d, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 22d, 10d, 0d)))
            let wall = doc.Objects.AddBrep(solid)
            from row in IO.lift(Springings.Semicircle.Rowed(new Arcade(2) { Piers = [2d] }))
            from id in ArchObjects.Definition.Add(doc, row)
            from opened in WallOpening.Open(doc, wall, [id])
            let parts = ArchObjects.Definition.ObjectIds(Live(doc, id))
            from chosen in Calls.Accepted(() => doc.Objects.Select(parts[bay]))
            from deleted in Calls.Script(doc, "! _Delete")
            from returned in IO.lift(() => Assert.Equal(parts.Order(), ArchObjects.Definition.ObjectIds(Live(doc, id)).Order()))
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from walled in Calls.Accepted(() => doc.Objects.Select(wall))
            from moved in Calls.Script(doc, "! _Move w0,0,0 w3,0,0")
            from kept in IO.lift(() => Assert.Equal((false, false), (Filled(doc, wall, first), Filled(doc, wall, second))))
            from freed in IO.lift(doc.Objects.UnselectAll)
            from restored in (Macro.Of(WallOpening.Definition, MacroStep.Word("Restore"), MacroStep.Of(wall)) with { Scripted = true }).Run(doc)
            from whole in IO.lift(() => Assert.Equal((true, true), (Filled(doc, wall, first), Filled(doc, wall, second))))
            select whole));
    }

    [Fact]
    public async Task AStoneArchCopiedAlongItsWallCutsASecondOpeningInTheSameUndoStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d first, Point3d second) = (new(0d, 1d, -1d), new(16d, 1d, -1d));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 30d, 10d, 0d)))
            let wall = doc.Objects.AddBrep(solid)
            from arch in ArchObjects.Definition.Add(doc, Springings.Semicircle with { Ring = Some(new ArchRing(1d, 0.5) { Count = 5 }) })
            from opened in WallOpening.Open(doc, wall, [arch])
            let standing = Present(doc)
            let records = doc.GetUndoRecords().Length
            from copied in WallOpening.Following(doc, "Copy", ObjectEdits.Transform(doc,
                new ObjectTarget.Ids(ArchObjects.Definition.ObjectIds(Live(doc, arch))), Transform.Translation(16d, 0d, 0d), deleteOriginal: false))
            from arches in ArchObjects.Definition.FindAll(doc)
            from cut in IO.lift(() => {
                Assert.Equal(2, arches.Count);
                Assert.Equal((false, false), (Filled(doc, wall, first), Filled(doc, wall, second)));
                Assert.Equal(records + 1, doc.GetUndoRecords().Length);
            })
            from undone in UndoRecords.Move(doc, -1)
            from returned in IO.lift(() => {
                Assert.Equal(standing, Present(doc));
                Assert.Equal((false, true), (Filled(doc, wall, first), Filled(doc, wall, second)));
            })
            select returned));
    }

    [Fact]
    public async Task ACutWallStatesItsStonesInMetersAndForgetsThemWithTheOpening() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from solid in use(() => Brep.CreateFromBox(new BoundingBox(-10d * metre, -metre, -2d * metre, 10d * metre, 10d * metre, 0d)))
            let wall = doc.Objects.AddBrep(solid)
            from span in IO.lift(ArchSpan.Validated(new Point3d(-5d * metre, 0d, 0d), new Point3d(5d * metre, 0d, 0d), Vector3d.ZAxis))
            from arch in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Semicircular), span) {
                Ring = Some(new ArchRing(metre, metre / 2d) { Count = 5, Rings = 2, Step = metre / 10d }),
            })
            from opened in WallOpening.Open(doc, wall, [arch])
            from stated in IO.lift(() => {
                Placed<MasonryOpening> opening = Assert.Single(Stated());
                Assert.Equal(18d * double.Pi, opening.Value.Outline.Area, 1e-6);
                Assert.Equal(0.5, opening.Value.Depth, 1e-9);
                Assert.Equal(-0.1, opening.Value.Units[0].Kind.Projection, 1e-9);
                Assert.Equal(ArchObjects.Definition.ObjectIds(Live(doc, arch)).Count, opening.Value.Units.Map(static unit => unit.Element).Distinct().Count);
                RhinoHost.PointsClose(new(metre, 6d * metre, -metre / 2d), opening.ToModel * new Point3d(1d, 6d, 0.5), doc.ModelAbsoluteTolerance);
            })
            from restored in WallOpening.For(doc, arch, restore: true)
            from forgotten in IO.lift(() => Assert.Empty(Stated()))
            select forgotten));

        Seq<Placed<MasonryOpening>> Stated() => CutWall.Openings.Read(Live(doc, doc.Objects.GetObjectList(ObjectType.Brep).First(static found => found is not ArchBrepObject).Id)).ThrowIfFail().IfNone([]);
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
            from opened in IO.lift(() => ArchObjects.Definition.State(Live(doc, placed)))
            from freed in IO.lift(() => {
                Assert.Equal(2d, WallOpening.Current(doc, placed, opened).Wall.ToFin().ThrowIfFail().Depth, doc.ModelAbsoluteTolerance);
                Assert.Equal((false, true), (Filled(doc, wall, atOpening), Filled(doc, wall, behindOpening)));
            })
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
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from outline in use(() => new PolylineCurve([
                Point3d.Origin, new(40d * metre, 0d, 0d), new(40d * metre, 0d, 10d * metre), new(0d, 0d, 6d * metre), Point3d.Origin]))
            from solid in use(() => Extrusion.Create(outline, metre / 2d, cap: true))
            let wall = doc.Objects.AddExtrusion(solid)
            let volume = Solid(doc, wall, static whole => whole.GetVolume())
            let records = doc.GetUndoRecords().Length
            let command = Macro.Of(ArchPlacement.Definition,
                MacroStep.Word("Wall"), MacroStep.Of(wall), MacroStep.Of(ArchPlacement.Type, ArchType.Lancet),
                MacroStep.Of(nameof(Arcade.Bays), 7d), MacroStep.Of(nameof(Arcade.Piers), string.Create(CultureInfo.InvariantCulture, $"{metre / 2d},{metre / 2d},{metre}")),
                MacroStep.Of(nameof(ArchState.Rise), 3.2 * metre), new Point3d(2d * metre, 0d, 0d), new Point3d(5d * metre, 0d, 0d)) with { Scripted = true }
            from drawn in command.Run(doc)
            from placed in ArchObjects.Definition.FindAll(doc)
            from standing in IO.lift(() => {
                Seq<Arch> bays = Assert.Single(placed).State.Stood;
                Assert.All(ArchObjects.Definition.ObjectIds(placed[0].Owner), id => Assert.True(Live(doc, id).IsSelected(checkSubObjects: false) > 0));
                Assert.Equal([2d, 5.5, 9d, 13d, 16.5, 20d, 24d], bays.Map(bay => double.Round(bay.Span.Start.X / metre, 6)));
                Assert.All(bays, bay => Assert.Equal(3.2, bay.Top.Z / metre, 1e-6));
                Assert.All(bays, bay => Assert.False(Filled(doc, wall, new Point3d(bay.Span.Frame.Origin.X, solid.GetBoundingBox(accurate: true).Center.Y, metre))));
                Assert.Equal(records + 1, doc.GetUndoRecords().Length);
            })
            from undone in UndoRecords.Move(doc, -1)
            from whole in IO.lift(() => {
                Assert.Equal([wall], Present(doc));
                Assert.Equal(volume, Solid(doc, wall, static whole => whole.GetVolume()), volume * 1e-6);
            })
            select whole));
    }

    [Fact]
    public async Task AnArchOnAParallelWallCannotCutThisWallOrChangeTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Guid parent, Guid arch, uint[] records) = await RhinoHost.RunAsync((
            from wall in use(static () => Brep.CreateFromBox(new BoundingBox(-2d, -1d, -22d, 8d, 10d, -20d)))
            let id = doc.Objects.AddBrep(wall)
            let span = ArchSpan.Create(Point3d.Origin, new Point3d(6d, 0d, 0d), Vector3d.ZAxis)
            from added in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Semicircular), span))
            from picked in Calls.Accepted(() => doc.Objects.Select(id))
            select (id, added, doc.GetUndoRecords().Select(static record => record.SerialNumber).ToArray())).Bracket().OnMainThread);

        Assert.Equal(Result.Failure, await CompletedAsync(doc, Macro.Of(WallOpening.Definition)));
        _ = await Expect.FailReasonAsync(
            IO.lift(() => ArchObjects.Definition.State(Assert.IsType<RhinoObject>(doc.Objects.FindId(arch), exactMatch: false)))
                .Bind(standing => WallOpening.Check(doc, Assert.IsType<RhinoObject>(doc.Objects.FindId(parent), exactMatch: false), standing)).OnMainThread,
            ArchReason.WallMissed);
        await RhinoHost.RunAsync(IO.lift(() => {
            Assert.False(Assert.IsType<RhinoObject>(doc.Objects.FindId(parent), exactMatch: false).IsHidden);
            Assert.Equal(new[] { parent, arch }.Order(), doc.Objects.GetObjectList(new ObjectEnumeratorSettings()).Select(static found => found.Id).Order());
            Assert.Equal(records, doc.GetUndoRecords().Select(static record => record.SerialNumber));
        }).OnMainThread);
    }

    [Fact]
    public async Task ALineAmongRingsRefusesSeparationWithoutLeavingLooseStonesOrDeletingAnArch() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Guid left, Guid line, Guid right, uint[] records) = await RhinoHost.RunAsync((
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            let shape = ArchShape.First(ArchType.Semicircular)
            let ring = new ArchRing(metre / 2d, metre) { Count = 3 }
            from leftSpan in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            from lineSpan in IO.lift(ArchSpan.Validated(new Point3d(6d * metre, 0d, 0d), new Point3d(10d * metre, 0d, 0d), Vector3d.ZAxis))
            from rightSpan in IO.lift(ArchSpan.Validated(new Point3d(12d * metre, 0d, 0d), new Point3d(16d * metre, 0d, 0d), Vector3d.ZAxis))
            from first in ArchObjects.Definition.Add(doc, new Arch(shape, leftSpan) { Ring = Some(ring) })
            from middle in ArchObjects.Definition.Add(doc, new Arch(shape, lineSpan))
            from last in ArchObjects.Definition.Add(doc, new Arch(shape, rightSpan) { Ring = Some(ring) })
            from selected in Calls.Accepted(() => doc.Objects.Select(first) && doc.Objects.Select(middle) && doc.Objects.Select(last))
            select (first, middle, last, doc.GetUndoRecords().Select(static record => record.SerialNumber).ToArray())).OnMainThread);
        Seq<Guid> laid = await RhinoHost.RunAsync(IO.lift(() => Present(doc)).OnMainThread);

        Assert.Equal(Result.Failure, await CompletedAsync(doc, Macro.Of(ArchEditing.Stones, MacroStep.Enter) with { Scripted = true }));
        _ = await Expect.FailReasonAsync(
            IO.lift(() => ArchObjects.Definition.State(Assert.IsType<RhinoObject>(doc.Objects.FindId(line), exactMatch: false))).OnMainThread
                .Bind(static held => ArchGeometry.Stones(ModelGrid.Model, held)), ArchReason.Line);
        await RhinoHost.RunAsync(IO.lift(() => {
            Assert.Equal(laid, Present(doc));
            Assert.All(Seq(left, line, right), owner => Assert.True(ArchObjects.Definition.State(Live(doc, owner)).IsSucc));
            Assert.Equal(records, doc.GetUndoRecords().Select(static record => record.SerialNumber));
        }).OnMainThread);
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
            from span in IO.lift(ArchSpan.Validated(new Point3d(-5d * metre, 0d, 0d), new Point3d(5d * metre, 0d, 0d), Vector3d.ZAxis))
            let arch = new Arch(ArchShape.First(ArchType.Semicircular), span) { Ring = Some(new ArchRing(metre, metre / 2d) { Count = 5, KeyWidth = 2d, Keystone = true, Projection = 1d }) }
            from id in ArchObjects.Definition.Add(doc, arch)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            from separated in (Macro.Of(ArchEditing.Stones, MacroStep.Enter) with { Scripted = true }).Run(doc)
            from numbered in IO.lift(() => {
                Assert.Null(doc.Objects.FindId(id));
                RhinoObject[] stones = [.. doc.Objects.GetObjectList(new ObjectEnumeratorSettings()).OrderBy(static stone => stone.Geometry.GetBoundingBox(accurate: true).Center.X)];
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
                    string label = $"{figure} {length.DisplaySymbol}³";
                    Assert.Equal(label, stone.Attributes.GetUserString(nameof(VolumeMassProperties.Volume)));
                    Assert.True(ArchObjects.Definition.State(stone).IsFail);
                });
            }).OnMainThread
            from undone in UndoRecords.Move(doc, -1)
            from original in IO.lift(() => Live(doc, id)).OnMainThread
            from recovered in IO.lift(ArchObjects.Definition.State(original))
            from restored in IO.lift(() => {
                Assert.Equal(Present(doc), toSeq(ArchObjects.Definition.ObjectIds(original).Order()));
                Assert.Equal(arch.Ring, recovered.Ring);
                Assert.Equal(7d * metre, original.Geometry.GetBoundingBox(accurate: true).Max.Y, doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select restored));
    }
}
