using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Xml;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Guid("9e6b2d40-7a1c-4c32-8c5a-2b3f4e5d6a7b")]

namespace Rasm.Rhino.Rui.Tests;

// --- [TYPES] ---------------------------------------------------------------------------

[CollectionDefinition(nameof(BuildDiagnostics), DisableParallelization = true)]
public sealed class BuildDiagnostics;

// --- [MODELS] --------------------------------------------------------------------------

internal abstract class PlotPlugIn : IDefined<PlugInDefinition> {
    private static readonly CommandItem<Macro>.Run s_open = new(
        new CommandPresentation("Open") { Icon = Some<IconResource>(new IconResource.Embedded(typeof(IconResource).Assembly, "presets.svg")) },
        new Macro("Open", []));

    static PlugInDefinition IDefined<PlugInDefinition>.Definition { get; } = new() {
        Toolbars = new RuiFile { Toolbars = [new("Files", [[s_open]])] },
    };
}

internal sealed class PlotHandler : PlotPlugIn {
    public static PlugInDefinition Definition { get; } = new();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(nameof(BuildDiagnostics))]
public sealed class ProgramTests(Fixtures fixtures) {

    // --- [DIAGNOSTICS]

    [Fact]
    public void AnIncompleteInvocationReportsAnArgumentErrorThatMSBuildCanLocate() {
        TextWriter previous = Console.Error;
        using StringWriter diagnostic = new(CultureInfo.InvariantCulture);
        try {
            Console.SetError(diagnostic);

            Assert.Equal(1, Program.Main(["Plot.csproj"]));

            Assert.StartsWith($"{AppDomain.CurrentDomain.FriendlyName} : error RUI0001 : ", diagnostic.ToString(), StringComparison.Ordinal);
        } finally {
            Console.SetError(previous);
        }
    }

    // --- [PUBLICATION]

    [Fact]
    public async Task TheInheritedDefinitionReplacesTheOldFileWithAButtonLinkedToItsCommandAndEmbeddedIcon() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string output = Path.Join(folder.FullName, "Plot.rui");
        string references = Path.Join(folder.FullName, "Plot.rui.references");
        await File.WriteAllLinesAsync(references, Directory.EnumerateFiles(AppContext.BaseDirectory, "*.dll"), TestContext.Current.CancellationToken);
        await File.WriteAllTextAsync(output, "<RhinoUI><obsolete/></RhinoUI>", TestContext.Current.CancellationToken);

        int status = Program.Main([Path.Join(folder.FullName, "Plot.csproj"), typeof(PlotHandler).Assembly.Location, output, references]);

        Assert.Equal(0, status);
        XmlDocument published = new();
        published.Load(output);
        XmlElement root = Assert.IsType<XmlElement>(published.DocumentElement);
        Assert.Equal(typeof(PlotPlugIn).Assembly.GetCustomAttribute<GuidAttribute>()?.Value, root.GetAttribute("plug_in_guid"));
        XmlNode? button = root.SelectSingleNode("tool_bars/tool_bar/tool_bar_item/left_macro_id");
        Assert.NotNull(button);
        Guid command = Guid.Parse(button.InnerText);
        XmlNode? macro = root.SelectSingleNode($"macros/macro_item[@guid='{command:D}']");
        Assert.NotNull(macro);
        Assert.Equal("! _Open", macro["script"]?.InnerText);
        Assert.Equal("Open", macro["text"]?["locale_1033"]?.InnerText);
        Guid icon = Guid.Parse(Assert.IsType<XmlElement>(macro).GetAttribute("bitmap_id"));
        Assert.NotNull(root.SelectSingleNode($"icons/icon[@guid='{icon:D}']/light/*[local-name()='svg']"));
    }
}
