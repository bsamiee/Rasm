using System.IO.Compression;
using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CatalogTests : IDisposable {
    private const string Catalog = """
        <Project>
            <PropertyGroup>
                <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>
                <FakeCVersion>1.0.0</FakeCVersion>
            </PropertyGroup>
            <ItemGroup>
                <PackageVersion Include="Fake.B"      Version="[1.0.0, 2.0.0)" />     <!-- ranged row -->
                <PackageVersion Include="Fake.A"      Version="1.0.0" />              <!-- plain row -->
                <PackageVersion Include="Fake.C"      Version="$(FakeCVersion)" />    <!-- property row -->
                <PackageVersion Include="Fake.D"      Version="[1.0.0]" />            <!-- exact row -->
            </ItemGroup>
        </Project>
        """;

    private readonly TempWorkspace _workspace = new();

    public void Dispose() => _workspace.Dispose();

    private CatalogTests Feed() {
        _workspace
            .Write("nuget.config", """<configuration><packageSources><clear /><add key="feed" value="feed" /></packageSources></configuration>""")
            .Write("Directory.Packages.props", Catalog)
            .Write("Workspace.slnx", """<Solution><Project Path="app/app.csproj" /></Solution>""")
            .Write("feed/.keep", "")
            .Write("app/app.csproj", TempWorkspace.Project("""<ItemGroup><PackageReference Include="Fake.A" /><PackageReference Include="Fake.B" /><PackageReference Include="Fake.C" /><PackageReference Include="Fake.D" /></ItemGroup>"""));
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

    [Fact]
    public async Task UpgradePreviewWritesNothingAndApplyMovesEachRowWithinItsRangeRewritingTheValueAlone() {
        string solution = Feed()._workspace.Located("Workspace.slnx");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        string previewed = await TempWorkspace.RunAsync("", cancellation, "upgrade", solution, "--dry-run");
        string previewedCatalog = _workspace.Read("Directory.Packages.props");
        string applied = await TempWorkspace.RunAsync("", cancellation, "upgrade", solution);

        Assert.Equal(Catalog, previewedCatalog);
        Assert.Equal(
            Catalog
                .Replace("""Version="1.0.0" />""", """Version="2.0.0" />""", StringComparison.Ordinal)
                .Replace("[1.0.0, 2.0.0)", "[1.10.0, 2.0.0)", StringComparison.Ordinal)
                .Replace("<FakeCVersion>1.0.0</FakeCVersion>", "<FakeCVersion>2.0.0</FakeCVersion>", StringComparison.Ordinal),
            _workspace.Read("Directory.Packages.props"));
        Assert.Equal(previewed, applied);
        Assert.Contains("Fake.B: [1.0.0, 2.0.0) -> [1.10.0, 2.0.0)", applied, StringComparison.Ordinal);
        Assert.DoesNotContain("Fake.D", applied, StringComparison.Ordinal);
    }
}
