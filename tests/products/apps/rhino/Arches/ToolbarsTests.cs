using System.Xml.Linq;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.PlugIns;
using Rasm.Rhino.UI;
using Rasm.Rhino.Viewport;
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
        File.Copy(generated, file);
        XDocument document = XDocument.Load(file);
        XElement macro = Assert.Single(document.Descendants("macro_item"), row =>
            row.Element("script")?.Value is { } script && script.EndsWith($"_{nameof(ArchChoice.Type)}=_{Arch.Semicircular.Key}", StringComparison.Ordinal));
        string invocation = Assert.IsType<XElement>(macro.Element("script")).Value;
        Guid icon = Guid.Parse(Assert.IsType<XAttribute>(macro.Attribute("bitmap_id")).Value);

        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Point3d start, Point3d end, Point3d crown, double tolerance) = await RhinoHost.RunAsync((
            from opened in use(() => Assert.IsType<ToolbarFile>(RhinoApp.ToolbarFiles.Open(file)),
                static open => IO.lift(() => Assert.True(open.Close(prompt: false))))
            from loaded in PlugInRegistry.LoadPlugIn(InputPath.Of(shell).ThrowIfFail())
            from inspected in IO.lift(() => {
                ToolbarGroupRow expected = Assert.Single(ArchesPlugIn.Definition.Toolbars.Match(static declared => declared.Groups, static () => []));
                ToolbarGroup group = Assert.IsType<ToolbarGroup>(opened.GetGroup(expected.Appearance.Caption));
                Assert.Equal(loaded, opened.Id);
                Assert.Equal(Toolbars.GroupId(loaded, expected), group.Id);
                Assert.Contains("<svg", opened.GetSvg(icon, darkMode: false), StringComparison.Ordinal);
                group.Visible = false;
                Assert.False(group.Visible);
                group.Visible = true;
                Assert.True(group.Visible);
            })
            from viewport in Viewports.Resolve(doc, new ViewportTarget.Active())
            from oriented in IO.lift(() => viewport.Viewport.SetConstructionPlane(Plane.WorldXY))
            from drawn in Documents.RunScript(doc, invocation + " 0,0,0 10,0,0", echo: false, None)
            from points in IO.lift(() => {
                Curve curve = Assert.IsAssignableFrom<Curve>(Assert.Single(doc.Objects).Geometry);
                Assert.True(curve.IsValid);
                return (curve.PointAtStart, curve.PointAtEnd, curve.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
            })
            select points).Bracket().OnUiThread());

        Assert.Equal(Point3d.Origin, start);
        Assert.Equal(new Point3d(10d, 0d, 0d), end);
        Assert.InRange(crown.DistanceTo(new Point3d(5d, 5d, 0d)), 0d, tolerance);
    }
}
