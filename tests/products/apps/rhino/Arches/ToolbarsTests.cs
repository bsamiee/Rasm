using System.Globalization;
using System.Xml.Linq;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.UI;
using Xunit;

namespace Arches.Tests;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class ToolbarsTests(Fixtures fixtures) {
    private static readonly string s_shell = Assert.IsType<string>(AppContext.GetData("RhinoPlugIn"));
    private static readonly IO<Unit> s_ready = InstalledPlugIns.Load(new PlugInReference.Located(FilePath.From(s_shell).ThrowIfFail()), new()).OnMainThread
        .Bind(static _ => MainLoop.Turn);

    [Fact]
    public async Task TheSemicircularButtonSelectsOneUndoableArchOnTheSecondPick() {
        XDocument toolbar = XDocument.Load(Path.ChangeExtension(s_shell, ".rui"));
        XElement button = Assert.Single(toolbar.Descendants("macro_item"), static row =>
            row.Element("script")?.Value.EndsWith("_Type=_Semicircular", StringComparison.Ordinal) is true);
        string script = Assert.IsType<XElement>(button.Element("script")).Value;
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);

        await RhinoHost.RunAsync((
            from ready in s_ready
            from oriented in Viewports.With(doc, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.SetConstructionPlane(Plane.WorldXY))).OnMainThread
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let span = new Line(new Point3d(-3d * metre, metre, 0d), new Point3d(7d * metre, metre, 0d))
            let invocation = string.Create(CultureInfo.InvariantCulture, $"{script} _Plane=_CPlane {span.From} {span.To}")
            from drawn in Products.Script(doc, invocation).OnMainThread
            from placed in IO.lift(() => {
                RhinoObject selected = Assert.Single(doc.Objects);
                Assert.True(selected.IsSelected(checkSubObjects: false) > 0);
                Curve curve = Assert.IsType<Curve>(selected.Geometry, exactMatch: false);
                Assert.InRange(curve.PointAtStart.DistanceTo(span.From), 0d, doc.ModelAbsoluteTolerance);
                Assert.InRange(curve.PointAtEnd.DistanceTo(span.To), 0d, doc.ModelAbsoluteTolerance);
                Assert.InRange(curve.PointAtNormalizedLength(0.5).DistanceTo(new Point3d(2d * metre, 6d * metre, 0d)), 0d, doc.ModelAbsoluteTolerance);
                Assert.Contains("Circular", Assert.Single(doc.GetUndoRecords()).Description, StringComparison.OrdinalIgnoreCase);
                return selected.Id;
            }).OnMainThread
            from undone in UndoRecords.Undo(doc).OnMainThread
            from removed in IO.lift(() => Assert.Null(doc.Objects.FindId(placed))).OnMainThread
            select removed).OnMainThread);
    }

    [Fact]
    public async Task MovingAWalledRingRecutsTheFullThicknessAndLeavesTheUncutParentHidden() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Arch arch = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d), Vector3d.ZAxis)) {
            Ring = Some(new ArchRing(1d, 0.5) { Count = 5 }),
        };
        await RhinoHost.RunAsync((
            from ready in s_ready
            from recording in Products.Changed(static () => HistorySettings.RecordingEnabled, static value => HistorySettings.RecordingEnabled = value, true)
            from replay in Products.Changed(static () => HistorySettings.UpdateEnabled, static value => HistorySettings.UpdateEnabled = value, true)
            from wall in use(static () => Brep.CreateFromBox(new BoundingBox(-10d, -1d, -2d, 10d, 10d, 0d)))
            let parent = doc.Objects.AddBrep(wall)
            from ring in Arch.Definition.Add(doc, arch)
            from picked in Products.Accepted(() => doc.Objects.Select(parent))
            from opened in Products.Script(doc, "! _ArchOpening").OnMainThread
            from cut in IO.lift(() => {
                Assert.True(doc.Objects.FindId(parent).IsHidden);
                RhinoObject child = Assert.Single(doc.Objects, obj => !obj.IsHidden && obj.Id != ring);
                Brep pierced = Assert.IsType<Brep>(child.Geometry);
                Assert.False(pierced.IsPointInside(new Point3d(-5.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.True(pierced.IsPointInside(new Point3d(7.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                return child.Id;
            }).OnMainThread
            from cleared in IO.lift(() => doc.Objects.UnselectAll())
            from selected in Products.Accepted(() => doc.Objects.Select(ring))
            from moved in Products.Script(doc, "! _Move w0,0,0 w2,0,0").OnMainThread
            from idle in MainLoop.Turn
            from recut in IO.lift(() => {
                Brep remaining = Assert.IsType<Brep>(doc.Objects.FindId(cut).Geometry);
                Assert.True(remaining.IsPointInside(new Point3d(-5.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.False(remaining.IsPointInside(new Point3d(7.5, 1d, -1.75), doc.ModelAbsoluteTolerance, strictlyIn: true));
                Assert.Equal(2d, doc.Objects.FindId(ring).Geometry.GetBoundingBox(true).Diagonal.Z, doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select recut).Bracket().OnMainThread);
    }

    [Fact]
    public async Task ALineAmongRingsRefusesSeparationWithoutLeavingLooseStonesOrDeletingAnArch() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Guid left, Guid line, Guid right, int history) = await RhinoHost.RunAsync((
            from ready in s_ready
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let shape = ArchShape.First(ArchType.Semicircular)
            let ring = new ArchRing(metre / 2d, metre) { Count = 3 }
            from first in Arch.Definition.Add(doc, new Arch(shape, ArchSpan.Create(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis)) { Ring = Some(ring) })
            from middle in Arch.Definition.Add(doc, new Arch(shape, ArchSpan.Create(new Point3d(6d * metre, 0d, 0d), new Point3d(10d * metre, 0d, 0d), Vector3d.ZAxis)))
            from last in Arch.Definition.Add(doc, new Arch(shape, ArchSpan.Create(new Point3d(12d * metre, 0d, 0d), new Point3d(16d * metre, 0d, 0d), Vector3d.ZAxis)) { Ring = Some(ring) })
            from selected in Products.Accepted(() => doc.Objects.Select(first) && doc.Objects.Select(middle) && doc.Objects.Select(last))
            select (first, middle, last, RhinoApp.CommandHistoryWindowText.Length)).OnMainThread);

        Fin<Unit> run = await RhinoHost.RunSafeAsync(Products.Script(doc, "! _ArchStones").OnMainThread);
        await RhinoHost.RunAsync((
            from idle in MainLoop.Turn
            from preserved in IO.lift(() => {
                Assert.Equal(new[] { left, line, right }.Order(), doc.Objects.Select(static obj => obj.Id).Order());
                Assert.All(doc.Objects, static obj => Assert.True(Arch.Definition.State(obj).IsSucc));
                Assert.True(run.IsFail || Command.LastCommandResult is Result.Failure);
                Assert.Contains(ArchReason.Line.Message, RhinoApp.CommandHistoryWindowText[history..], StringComparison.Ordinal);
            }).OnMainThread
            select preserved).OnMainThread);
    }

    [Fact]
    public async Task SeparatingStonesNumbersTheGroupFromTheLeftAndUndoRestoresTheEditableRing() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from ready in s_ready
            let metre = LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits)
            let span = ArchSpan.Create(new Point3d(-5d * metre, 0d, 0d), new Point3d(5d * metre, 0d, 0d), Vector3d.ZAxis)
            let arch = new Arch(ArchShape.First(ArchType.Semicircular), span) { Ring = Some(new ArchRing(metre, metre / 2d) { Count = 5 }) }
            from id in Arch.Definition.Add(doc, arch)
            from selected in Products.Accepted(() => doc.Objects.Select(id))
            from separated in Products.Script(doc, "! _ArchStones").OnMainThread
            from numbered in IO.lift(() => {
                Assert.Null(doc.Objects.FindId(id));
                RhinoObject[] stones = [.. doc.Objects.OrderBy(static stone => stone.Geometry.GetBoundingBox(true).Center.X)];
                Assert.Equal(["1", "2", "3", "4", "5"], stones.Select(static stone => stone.Attributes.Name));
                Assert.Single(stones.Select(static stone => Assert.Single(stone.GetGroupList())).Distinct());
                double volume = 11d * double.Pi / 20d * double.Pow(metre, 3d);
                string label = Localization.FormatVolume(volume, doc.ModelUnits.ToUnitSystem(out double _), doc.DimStyles.Current, alternate: false);
                Assert.All(stones, stone => {
                    Assert.True(Assert.IsType<Brep>(stone.Geometry).IsSolid);
                    Assert.Equal(label, stone.Attributes.GetUserString("Volume"));
                    Assert.True(Arch.Definition.State(stone).IsFail);
                });
            }).OnMainThread
            from undone in UndoRecords.Undo(doc).OnMainThread
            from restored in IO.lift(() => {
                RhinoObject original = Assert.Single(doc.Objects);
                Assert.Equal(id, original.Id);
                Assert.True(Arch.Definition.State(original).IsSucc);
            }).OnMainThread
            select restored).OnMainThread);
    }
}
