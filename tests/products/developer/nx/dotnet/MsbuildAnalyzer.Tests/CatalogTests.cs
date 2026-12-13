using System.IO.Compression;
using System.Text;
using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CatalogTests : IDisposable {
    private const string Catalog = """
        <Project>
            <PropertyGroup>
                <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>
                <FakeCVersion Condition="'on' == 'off'">3.0.0</FakeCVersion><FakeCVersion>1.0.0</FakeCVersion>
            </PropertyGroup>
            <ItemGroup>
                <PackageVersion Include="Fake.A"
                    Version = '1.0.0' /><PackageVersion Include="Fake.B" Version="[1.0.0, 2.0.0)" /> <!-- Version="[1.0.0, 2.0.0)" is an example -->
                <PackageVersion Include="Fake.C"      Version="$(FakeCVersion)" />    <!-- property row -->
                <PackageVersion Include="Fake.D" Version="[1.0.0]" />
            </ItemGroup>
        </Project>
        """;

    private readonly TempWorkspace _workspace = new();

    public void Dispose() => _workspace.Dispose();

    private CatalogTests Feed(string catalog, Encoding encoding) {
        _workspace
            .Write("nuget.config", """<configuration><packageSources><clear /><add key="feed" value="feed" /></packageSources></configuration>""")
            .Write("Workspace.slnx", """<Solution><Project Path="app/app.csproj" /></Solution>""")
            .Write("feed/.keep", "")
            .Write("app/app.csproj", TempWorkspace.Project("""<ItemGroup><PackageReference Include="Fake.A" /><PackageReference Include="Fake.B" /><PackageReference Include="Fake.C" /><PackageReference Include="Fake.D" /></ItemGroup>"""));
        File.WriteAllText(_workspace.Located("Directory.Packages.props"), catalog, encoding);
        string[] ids = ["Fake.A", "Fake.B", "Fake.C", "Fake.D"];
        string[] versions = ["1.0.0", "1.2.0", "1.10.0", "2.0.0"];
        Array.ForEach(ids, id => Array.ForEach(versions, version => {
            using ZipArchive archive = ZipFile.Open(_workspace.Located($"feed/{id}.{version}.nupkg"), ZipArchiveMode.Create);
            using StreamWriter nuspec = new(archive.CreateEntry($"{id}.nuspec").Open());
            nuspec.Write($"""<?xml version="1.0"?><package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"><metadata><id>{id}</id><version>{version}</version><authors>t</authors><description>t</description></metadata></package>""");
        }));
        return this;
    }

    // --- [UPGRADE]

    [Theory]
    [InlineData("\n", false, "<!-- default -->1.0.0")]
    [InlineData("\r\n", true, "<![CDATA[ 1.0.0 ]]><!-- default -->")]
    [InlineData("\r", false, "1.0.0")]
    public async Task UpgradeRewritesOnlySelectedValues(string newline, bool bom, string property) {
        string catalog = Catalog.Replace("<FakeCVersion>1.0.0", $"<FakeCVersion>{property}", StringComparison.Ordinal).ReplaceLineEndings(newline);
        Encoding encoding = new UTF8Encoding(bom);
        string solution = Feed(catalog, encoding)._workspace.Located("Workspace.slnx");
        string file = _workspace.Located("Directory.Packages.props");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        string previewed = await TempWorkspace.RunAsync("", cancellation, "upgrade", solution, "--dry-run");
        byte[] untouched = await File.ReadAllBytesAsync(file, cancellation);
        Assert.Equal([.. encoding.GetPreamble(), .. encoding.GetBytes(catalog)], untouched);
        string applied = await TempWorkspace.RunAsync("", cancellation, "upgrade", solution);
        string expected = catalog
            .Replace("Version = '1.0.0'", "Version = '2.0.0'", StringComparison.Ordinal)
            .Replace("""Version="[1.0.0, 2.0.0)" />""", """Version="[1.10.0, 2.0.0)" />""", StringComparison.Ordinal)
            .Replace($"<FakeCVersion>{property}</FakeCVersion>", $"<FakeCVersion>{property.Replace("1.0.0", "2.0.0", StringComparison.Ordinal)}</FakeCVersion>", StringComparison.Ordinal);
        byte[] rewritten = await File.ReadAllBytesAsync(file, cancellation);
        Assert.Equal([.. encoding.GetPreamble(), .. encoding.GetBytes(expected)], rewritten);
        Assert.Equal(previewed, applied);
        Assert.Contains("Fake.B: [1.0.0, 2.0.0) -> [1.10.0, 2.0.0)", applied, StringComparison.Ordinal);
        Assert.DoesNotContain("Fake.D", applied, StringComparison.Ordinal);
    }
}
