using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Xml.Linq;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Toolbars;
using Rasm.Testing;
using Xunit;

[assembly: Guid("9e6b2d40-7a1c-4c32-8c5a-2b3f4e5d6a7b")]

namespace Darbast.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal abstract class PlotPlugIn : IDefined<PlugInDefinition> {
    static PlugInDefinition IDefined<PlugInDefinition>.Definition { get; } = new() {
        Toolbars = new RuiFile {
            Toolbars = [new("Files", [[new CommandItem<Macro>(
                new CommandPresentation("Open") { Icon = Some<IconResource>(new IconResource.Embedded(typeof(PlotPlugIn).Assembly, "Open.svg")) },
                new Macro("Open"))]])],
        },
    };
}

internal sealed class PlotHandler : PlotPlugIn {
    public static PlugInDefinition Definition { get; } = new();
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProgramTests(Fixtures fixtures) {
    [Fact]
    public void AnIncompleteInvocationReportsAnArgumentErrorThatMSBuildCanLocate() {
        using StringWriter diagnostic = new(CultureInfo.InvariantCulture);

        Assert.Equal(1, Program.Run(["Plot.csproj"], diagnostic));

        Assert.StartsWith($"{AppDomain.CurrentDomain.FriendlyName} : error RUI0001 : ", diagnostic.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheInheritedDefinitionReplacesTheOldFileWithAButtonLinkedToItsCommandAndEmbeddedIcon() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string output = Path.Join(folder.FullName, "Plot.rui");
        string references = Path.Join(folder.FullName, "Plot.rui.references");
        await File.WriteAllLinesAsync(references, Directory.EnumerateFiles(AppContext.BaseDirectory, "*.dll"), TestContext.Current.CancellationToken);
        await File.WriteAllTextAsync(output, "<RhinoUI><obsolete/></RhinoUI>", TestContext.Current.CancellationToken);

        int status = Program.Main([Path.Join(folder.FullName, "Plot.csproj"), typeof(PlotHandler).Assembly.Location, output, references]);

        Assert.Equal(0, status);
        XElement root = XElement.Load(output);
        Assert.Null(root.Element("obsolete"));
        Assert.Equal(typeof(PlotPlugIn).Assembly.GetCustomAttribute<GuidAttribute>()?.Value, (string?)root.Attribute("plug_in_guid"));
        Guid command = (Guid)Assert.Single(root.Elements("tool_bars").Elements("tool_bar").Elements("tool_bar_item").Elements("left_macro_id"));
        XElement macro = Assert.Single(root.Elements("macros").Elements("macro_item"), item => (Guid?)item.Attribute("guid") == command);
        Assert.Equal("! _Open", Assert.Single(macro.Elements("script")).Value);
        Assert.Equal("Open", Assert.Single(macro.Elements("text").Elements("locale_1033")).Value);
        Guid icon = (Guid)Assert.Single(macro.Attributes("bitmap_id"));
        XElement image = Assert.Single(root.Elements("icons").Elements("icon"), item => (Guid?)item.Attribute("guid") == icon);
        Assert.Single(image.Elements("light").Elements(), static element => element.Name.LocalName is "svg");
    }
}
