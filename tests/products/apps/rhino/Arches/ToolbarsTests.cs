using System.Globalization;
using System.Xml.Linq;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI;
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
            row.Element("script")?.Value is { } script && script.EndsWith($"_{nameof(ArchChoice.Type)}=_{Arch.Semicircular.Key}", StringComparison.Ordinal));
        Plane drawing = Plane.WorldXY;
        Line span = new(drawing.Origin, drawing.PointAt(10d, 0d));
        string invocation = string.Create(CultureInfo.InvariantCulture, $"{Assert.IsType<XElement>(macro.Element("script")).Value} {span.From} {span.To}");
        Guid icon = Guid.Parse(Assert.IsType<XAttribute>(macro.Attribute("bitmap_id")).Value);
        ToolbarGroupRow expected = Assert.Single(ArchesPlugIn.Definition.Toolbars.Match(static declared => declared.Groups, static () => []));
        XElement dock = Assert.Single(document.Descendants("dock_bar_info"));
        Assert.Equal(expected.Visible, (bool?)dock.Attribute("visible"));
        dock.SetAttributeValue("visible", !expected.Visible);
        document.Save(file);

        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d start, Point3d end, Point3d crown, double tolerance) = await RhinoHost.RunAsync((
            from opened in use(() => Assert.IsType<ToolbarFile>(RhinoApp.ToolbarFiles.Open(file)),
                static open => IO.lift(() => Assert.True(open.Close(prompt: false))).OnUiThread())
            let native = Assert.IsType<ToolbarGroup>(opened.GetGroup(expected.Appearance.Caption))
            from ready in RhinoHost.IdleTurn
            from hidden in IO.lift(() => Assert.NotEqual(expected.Visible, native.Visible)).OnUiThread()
            from path in IO.lift(InputPath.Of(shell))
            from loaded in PlugInRegistry.LoadPlugIn(path).OnUiThread()
            from idle in RhinoHost.IdleTurn
            from inspected in IO.lift(() => {
                Assert.Equal(loaded, opened.Id);
                Assert.Equal(Toolbars.GroupId(loaded, expected), native.Id);
                Assert.Equal(expected.Visible, native.Visible);
                Assert.Contains("<svg", opened.GetSvg(icon, darkMode: false), StringComparison.Ordinal);
            }).OnUiThread()
            from viewport in Viewports.Resolve(doc, new ViewportTarget.Active()).OnUiThread()
            from oriented in IO.lift(() => viewport.Viewport.SetConstructionPlane(drawing)).OnUiThread()
            from drawn in Documents.RunScript(doc, invocation, echo: false, None).OnUiThread()
            from points in IO.lift(() => {
                Curve curve = Assert.IsType<Curve>(Assert.Single(doc.Objects).Geometry, exactMatch: false);
                Assert.True(curve.IsValid);
                return (curve.PointAtStart, curve.PointAtEnd, curve.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
            }).OnUiThread()
            select points).Bracket().OnUiThread());

        Assert.InRange(start.DistanceTo(span.From), 0d, tolerance);
        Assert.InRange(end.DistanceTo(span.To), 0d, tolerance);
        Assert.InRange(crown.DistanceTo(span.PointAt(0.5) + (drawing.YAxis * span.Length / 2d)), 0d, tolerance);
    }
}
