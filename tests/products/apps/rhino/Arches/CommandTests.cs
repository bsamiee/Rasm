using System.Globalization;
using System.Xml.Linq;
using Arches.Commands;
using Arches.Modeling;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Arches.Modeling.Profiles;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.ApplicationSettings;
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
            from undone in UndoRecords.Undo(doc)
            from removed in IO.lift(() => Assert.Null(doc.Objects.FindId(placed))).OnMainThread
            select removed));
    }

    public static TheoryData<string, string, double, bool> Placements
        => new(ProfilesTests.Proportions.Select(static row => {
            (string key, double proportion) = row.Data;
            ArchType type = ArchType.Get(key);
            return (type.Family.Key, key, 4d * proportion, type.Own.IsSome);
        })) {
            { nameof(ArchFamily.Circular), nameof(ArchType.Segmental), -1d, true },
            { nameof(ArchFamily.Circular), nameof(ArchType.Segmental), 2d, true },
            { nameof(ArchFamily.Horseshoe), nameof(ArchType.PointedHorseshoe), 4d, true },
            { nameof(ArchFamily.Gothic), nameof(ArchType.Drop), 3d, true },
            { nameof(ArchFamily.Catenary), nameof(ArchType.Elliptical), 1d, true },
            { nameof(ArchFamily.Flat), nameof(ArchType.CamberedJack), 0.2, true },
        };

    [Theory]
    [MemberData(nameof(Placements))]
    public async Task AFamilyScriptEndsOnItsLastPickAndSelectsTheNamedProfile(string family, string type, double height, bool chosen) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from oriented in Viewports.With(doc, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY)))
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let end = new Point3d(4d * metre, 0d, 0d)
            let top = new Point3d(2d * metre, height * metre, 0d)
            let crown = chosen ? string.Create(CultureInfo.InvariantCulture, $" {top}") : ""
            let script = string.Create(CultureInfo.InvariantCulture, $"_-{family}{nameof(Arch)} _{nameof(PlacementSession.Type)}=_{type} 0,0,0 {end}{crown}")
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
            let command = Macro.Of(ArchPlacement.Definitions[ArchFamily.FourCentered],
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
            let command = Macro.Of(ArchPlacement.Definitions[ArchFamily.Circular],
                MacroStep.Of(ArchPlacement.Type, ArchType.Semicircular),
                new MacroStep.Assign(nameof(PlacementSession.Stones), ScriptValue.On),
                new MacroStep.Assign(nameof(ArchRing.Count), new ScriptValue.Number(Count)),
                new MacroStep.Assign(nameof(ArchRing.Depth), new ScriptValue.Number(depth * metre))) with { Scripted = true, Entry = MacroEntry.Input }
            let history = RhinoApp.CommandHistoryWindowText.Length
            let script = string.Create(CultureInfo.InvariantCulture, $"{command.Text.ThrowIfFail()} 0,0,0 {span * metre},0,0")
            from drawn in Calls.Script(doc, script)
            from placed in IO.lift(() => {
                Brep ring = Assert.IsType<Brep>(Assert.Single(doc.Objects).Geometry);
                using Shapes<Brep> stones = new(toSeq(ring.GetConnectedComponents()));
                int fits = (int)double.Floor(span * double.Pi / 0.1);
                Assert.Equal(int.Min(Count, fits), stones.Values.Count);
                Assert.Equal(Count > fits, RhinoApp.CommandHistoryWindowText[history..].Contains(ArchReason.StonesThin.Message, StringComparison.Ordinal));
                BoundingBox bounds = ring.GetBoundingBox(accurate: true);
                Assert.Equal(double.Min(0d, -depth * metre), bounds.Min.Z, doc.ModelAbsoluteTolerance);
                Assert.Equal(double.Max(0d, -depth * metre), bounds.Max.Z, doc.ModelAbsoluteTolerance);
            })
            select placed));
    }

    [Fact]
    public async Task OppositeJambAnglesTypedIntoArchEditSkewTheBackWithoutChangingItsWidth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from span in IO.lift(ArchSpan.Validated(new Point3d(-5d * metre, 0d, 0d), new Point3d(5d * metre, 0d, 0d), Vector3d.ZAxis))
            let arch = new Arch(ArchShape.First(ArchType.Semicircular), span) { Ring = Some(new ArchRing(metre, 2d * metre) { Count = 5 }) }
            from id in ArchObjects.Definition.Add(doc, arch)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            let edit = Macro.Of(ArchEditing.Edit, new MacroStep.Assign(nameof(ArchRing.LeftJamb), new ScriptValue.Number(-45d)),
                new MacroStep.Assign(nameof(ArchRing.RightJamb), new ScriptValue.Number(45d)), new MacroStep.Enter()) with { Scripted = true, Entry = MacroEntry.Input }
            from edited in edit.Run(doc)
            from measured in IO.lift(() => {
                Brep result = Assert.IsType<Brep>(Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Geometry);
                BoundingBox back = new(result.Vertices.Select(static vertex => vertex.Location)
                    .Where(point => double.Abs(point.Z + 2d * metre) <= doc.ModelAbsoluteTolerance));
                Assert.Equal(-4d * metre, back.Min.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(8d * metre, back.Max.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(-6d * metre, result.GetBoundingBox(accurate: true).Min.X, doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select measured));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task MovingAWalledRingRecutsTheFullThicknessAndLeavesTheUncutParentHidden(bool extruded) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Arch arch = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d), Vector3d.ZAxis)) {
            Ring = Some(new ArchRing(1d, 0.5) { Count = 5 }),
        };
        await RhinoHost.RunAsync(RhinoHost.Native(
            from recording in Scopes.Changed(static () => HistorySettings.RecordingEnabled, static value => HistorySettings.RecordingEnabled = value, value: true)
            from replay in Scopes.Changed(static () => HistorySettings.UpdateEnabled, static value => HistorySettings.UpdateEnabled = value, value: true)
            let box = new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)
            from wall in use<GeometryBase>(() => extruded ? Extrusion.CreateBoxExtrusion(new Box(box), cap: true) : Brep.CreateFromBox(box))
            let parent = doc.Objects.Add(wall)
            from ring in ArchObjects.Definition.Add(doc, arch)
            from picked in Calls.Accepted(() => doc.Objects.Select(parent))
            from opened in Macro.Of(WallOpening.Definition).Run(doc)
            let owner = Assert.IsType<RhinoObject>(doc.Objects.FindId(ring), exactMatch: false)
            from attached in IO.lift(ArchObjects.Definition.State(owner))
            from fit in IO.lift(attached.Wall.ToFin())
            from cut in IO.lift(() => {
                Assert.True(Assert.IsType<RhinoObject>(doc.Objects.FindId(parent), exactMatch: false).IsHidden);
                Assert.Equal(2d, fit.Depth, doc.ModelAbsoluteTolerance);
                RhinoObject child = Assert.Single(doc.Objects, obj => !obj.IsHidden && obj.Id != ring);
                Brep pierced = Assert.IsType<Brep>(child.Geometry);
                Assert.False(pierced.IsPointInside(new Point3d(-5.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.True(pierced.IsPointInside(new Point3d(7.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                return child.Id;
            }).OnMainThread
            from cleared in IO.lift(doc.Objects.UnselectAll)
            from selected in Calls.Accepted(() => doc.Objects.Select(ring))
            from moved in RhinoHost.Observed(
                DocumentEvents.ObjectReplaced.In(doc).Choose(change => change.Added.Id == cut || change.Deleted.Id == cut ? Some(cut) : None),
                Calls.Script(doc, "! _Move w0,0,0 w2,0,0"))
            from recut in IO.lift(() => {
                Brep remaining = Assert.IsType<Brep>(Assert.IsType<RhinoObject>(doc.Objects.FindId(cut), exactMatch: false).Geometry);
                Assert.True(remaining.IsPointInside(new Point3d(-5.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.False(remaining.IsPointInside(new Point3d(7.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.True(Assert.IsType<RhinoObject>(doc.Objects.FindId(parent), exactMatch: false).IsHidden);
                RhinoObject movedRing = Assert.IsType<RhinoObject>(doc.Objects.FindId(ring), exactMatch: false);
                Assert.Equal(0.5d, movedRing.Geometry.GetBoundingBox(accurate: true).Diagonal.Z, doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select recut));
    }

    [Fact]
    public async Task AWallOpeningCutsOnlyTheLeafTouchingTheArchAndRestoreRecoversBothLeaves() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Arch arch = Springings.Semicircle;
        Point3d atOpening = new(0d, 1d, -1d);
        Point3d behindOpening = new(0d, 1d, -11d);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from recording in Scopes.Changed(static () => HistorySettings.RecordingEnabled, static value => HistorySettings.RecordingEnabled = value, value: true)
            from front in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)))
            from back in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -12d, 10d, 10d, -10d)))
            from assembled in IO.lift(() => front.Append(back))
            let wall = doc.Objects.AddBrep(front)
            from placed in ArchObjects.Definition.Add(doc, arch)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall))
            from cut in Macro.Of(WallOpening.Definition).Run(doc)
            let owner = Assert.IsType<RhinoObject>(doc.Objects.FindId(placed), exactMatch: false)
            from opened in IO.lift(ArchObjects.Definition.State(owner))
            from fit in IO.lift(opened.Wall.ToFin())
            from freed in IO.lift(() => {
                Assert.Equal(2d, fit.Depth, doc.ModelAbsoluteTolerance);
                Brep[] leaves = [.. doc.Objects.Where(static found => !found.IsHidden).Select(static found => found.Geometry).OfType<Brep>()];
                Assert.DoesNotContain(leaves, leaf => leaf.IsPointInside(atOpening, doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.Contains(leaves, leaf => leaf.IsPointInside(behindOpening, doc.ModelAbsoluteTolerance, strictlyIn: true));
            })
            from restored in WallOpening.For(doc, placed, restore: true)
            from repaired in IO.lift(() => {
                RhinoObject source = Assert.IsType<RhinoObject>(doc.Objects.FindId(wall), exactMatch: false);
                Assert.False(source.IsHidden);
                Brep whole = Assert.IsType<Brep>(source.Geometry);
                Assert.True(whole.IsPointInside(atOpening, doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.True(whole.IsPointInside(behindOpening, doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.Equal(new[] { wall, placed }.Order(), doc.Objects.GetObjectList(new ObjectEnumeratorSettings()).Select(static found => found.Id).Order());
            })
            select repaired));
    }

    [Fact]
    public async Task AnArchOnAParallelWallCannotCutThisWallOrLeaveAHistoryChild() {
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

        Assert.Equal(Result.Failure, await CompletedAsync(doc, Macro.Of(ArchEditing.Stones, new MacroStep.Enter()) with { Scripted = true }));
        _ = await Expect.FailReasonAsync(
            IO.lift(() => ArchObjects.Definition.State(Assert.IsType<RhinoObject>(doc.Objects.FindId(line), exactMatch: false))).OnMainThread
                .Bind(static held => ArchGeometry.Stones(ModelGrid.Model, held)), ArchReason.Line);
        await RhinoHost.RunAsync(IO.lift(() => {
            Assert.Equal(new[] { left, line, right }.Order(), doc.Objects.GetObjectList(new ObjectEnumeratorSettings()).Select(static found => found.Id).Order());
            Assert.All(doc.Objects, static obj => Assert.True(ArchObjects.Definition.State(obj).IsSucc));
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
            from separated in (Macro.Of(ArchEditing.Stones, new MacroStep.Enter()) with { Scripted = true }).Run(doc)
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
            from undone in UndoRecords.Undo(doc)
            from original in IO.lift(() => Assert.Single(doc.Objects)).OnMainThread
            from recovered in IO.lift(ArchObjects.Definition.State(original))
            from restored in IO.lift(() => {
                Assert.Equal(id, original.Id);
                Assert.Equal(arch.Ring, recovered.Ring);
                Assert.Equal(7d * metre, original.Geometry.GetBoundingBox(accurate: true).Max.Y, doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select restored));
    }
}
