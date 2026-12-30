using System.Runtime.InteropServices;
using System.Xml.Linq;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Toolbars;
using Rasm.Storage.Files;
using Rasm.Testing;
using Xunit;

[assembly: Guid("9e6b2d40-7a1c-4c32-8c5a-2b3f4e5d6a7b")]

namespace Rasm.RhinoCommon.Pure.Tests.PlugIns.Toolbars;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RuiDocumentTests(Fixtures fixtures) {
    [Theory]
    [InlineData("Open", "Öffnen", null)]
    [InlineData("Close", "Schließen", null)]
    [InlineData("Export", "Exportieren", "Exporter")]
    public void NamedAndNumericLocalesMergeWithExactTranslationsAheadOfContextualOnes(string caption, string german, string? french) {
        CommandItem<Macro> action = new(new CommandPresentation("File") { Caption = caption }, new Macro("Open"));
        RuiFile file = new() { Toolbars = [new("Files", [[action]])] };

        XDocument document = RuiDocument.Of(typeof(RuiDocumentTests).Assembly, file, []).ThrowIfFail();

        XElement text = Assert.Single(document.Descendants("tool_bar_item").Elements("text"));
        Assert.Equal(caption, Assert.Single(text.Elements("locale_1033")).Value);
        Assert.Equal(german, Assert.Single(text.Elements("locale_1031")).Value);
        Assert.Equal(french, text.Element("locale_1036")?.Value);
    }

    [Fact]
    public void TwoDifferentToolbarsCannotClaimTheSameIdentity() {
        CommandItem<Macro> open = new("Open", new Macro("Open"));
        CommandItem<Macro> save = new("Save", new Macro("Save"));
        RuiFile file = new() { Toolbars = [new("Files", [[open]]), new("Files", [[save]])] };

        Expect.FailedReason(RuiDocument.Of(typeof(RuiDocumentTests).Assembly, file, []), RuiReason.Repeated);
    }

    [Fact]
    public void AButtonCannotReferenceAMissingEmbeddedDrawing() {
        IconResource icon = new IconResource.Embedded(typeof(RuiDocumentTests).Assembly, "missing.svg");
        CommandItem<Macro> item = new(new CommandPresentation("Plot") { Icon = Some(icon) }, new Macro("Print"));
        RuiFile file = new() { Toolbars = [new("Files", [[item]])] };

        Assert.Equal("missing.svg", Expect.FailedReason(RuiDocument.Of(typeof(RuiDocumentTests).Assembly, file, []), RuiReason.Missing).Subject);
    }

    [Fact]
    public Task ARefusedOrUnloadablePlugInLeavesThePreviousToolbarIntact()
        => Assert.AllAsync(Seq<(string Assembly, RuiReason Reason)>(
            ("PlotMaC.dll", RuiReason.Ignored), ("PlotWIN.dll", RuiReason.Ignored), ("PlotLinux.dll", RuiReason.Ignored), ("Plot.dll", RuiReason.Unloadable)), async row => {
                DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
                string path = Path.Join(folder.FullName, "Plot.rui");
                byte[] published = "\uFEFF<RhinoUI><tool_bars/></RhinoUI>"u8.ToArray();
                await File.WriteAllBytesAsync(path, published, TestContext.Current.CancellationToken);
                FilePath input = FilePath.From(Path.Join(folder.FullName, row.Assembly)).ThrowIfFail();

                await Expect.FailReasonAsync(RuiDocument.Write(input, FilePath.From(path).ThrowIfFail()), row.Reason);

                Assert.Equal(published, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
                Assert.Equal(path, Assert.Single(Directory.EnumerateFiles(folder.FullName)));
            });

    [Fact]
    public async Task RemovingTheLastToolbarOnlyDeletesTheObsoleteFile() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string obsolete = Path.Join(folder.FullName, "Plot.rui");
        string neighbor = Path.Join(folder.FullName, "Other.rui");
        await File.WriteAllTextAsync(obsolete, "<RhinoUI/>", TestContext.Current.CancellationToken);
        await File.WriteAllTextAsync(neighbor, "<RhinoUI/>", TestContext.Current.CancellationToken);

        await RuiDocument.Write(FilePath.From(typeof(Fixtures).Assembly.Location).ThrowIfFail(), FilePath.From(obsolete).ThrowIfFail())
            .RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(neighbor, Assert.Single(Directory.EnumerateFiles(folder.FullName)));
    }
}
