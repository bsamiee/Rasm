using System.Globalization;
using System.Xml.Linq;
using Arches.Profiles;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ToolbarsTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task GeneratedToolbarLoadsAndItsSemicircularMacroDrawsTheExpectedProfile() {
        string shell = Assert.IsType<string>(AppContext.GetData("RhinoPlugIn"));
        string generated = Path.ChangeExtension(shell, ".rui");
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string file = Path.Combine(folder.FullName, Path.GetFileName(generated));
        XDocument document = XDocument.Load(generated);
        XElement macro = Assert.Single(document.Descendants("macro_item"), static row =>
            row.Element("script")?.Value is { } script && script.EndsWith($"_{nameof(ArchShape.Type)}=_{ArchType.Semicircular.Key}", StringComparison.Ordinal));
        Plane drawing = Plane.WorldXY;
        Line span = new(drawing.Origin, drawing.PointAt(10d, 0d));
        string invocation = string.Create(CultureInfo.InvariantCulture, $"{Assert.IsType<XElement>(macro.Element("script")).Value} _Plane=_CPlane {span.From} {span.To}");
        Guid icon = Guid.Parse(Assert.IsType<XAttribute>(macro.Attribute("bitmap_id")).Value);
        ToolbarContainer expected = Assert.Single(ArchesPlugIn.Definition.Toolbars.Map(static declared => declared.Containers).IfNone([]));
        XElement dock = Assert.Single(document.Descendants("dock_bar_info"));
        Assert.Equal(expected.Visible, (bool?)dock.Attribute("visible"));
        dock.SetAttributeValue("visible", !expected.Visible);
        document.Save(file);

        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath plugIn = FilePath.From(shell).ThrowIfFail();
        (Point3d start, Point3d end, Point3d crown, double tolerance) = await RhinoHost.RunAsync((
            from opened in use(() => Assert.IsType<ToolbarFile>(RhinoApp.ToolbarFiles.Open(file)),
                static open => IO.lift(() => Assert.True(open.Close(prompt: false))).OnMainThread)
            let native = Assert.IsType<ToolbarGroup>(opened.GetGroup(expected.Presentation.Name))
            from ready in MainLoop.Turn
            from hidden in IO.lift(() => Assert.NotEqual(expected.Visible, native.Visible)).OnMainThread
            from loaded in InstalledPlugIns.Load(new PlugInReference.Located(plugIn), new()).OnMainThread
            from idle in MainLoop.Turn
            from inspected in IO.lift(() => {
                Assert.Equal(loaded, opened.Id);
                Assert.Equal(expected.Id(loaded), native.Id);
                Assert.Equal(expected.Visible, native.Visible);
                Assert.Contains("<svg", opened.GetSvg(icon, darkMode: false), StringComparison.Ordinal);
            }).OnMainThread
            from oriented in Viewports.With(doc, new ViewportTarget.Active(), viewport => IO.lift(() => viewport.Viewport.SetConstructionPlane(drawing))).OnMainThread
            from drawn in Products.Script(doc, invocation).OnMainThread
            from points in IO.lift(() => {
                Curve curve = Assert.IsType<Curve>(Assert.Single(doc.Objects).Geometry, exactMatch: false);
                Assert.True(curve.IsValid);
                return (curve.PointAtStart, curve.PointAtEnd, curve.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
            }).OnMainThread
            select points).Bracket().OnMainThread);

        Assert.InRange(start.DistanceTo(span.From), 0d, tolerance);
        Assert.InRange(end.DistanceTo(span.To), 0d, tolerance);
        Assert.InRange(crown.DistanceTo(span.PointAt(0.5) + drawing.YAxis * span.Length / 2d), 0d, tolerance);
    }
}
