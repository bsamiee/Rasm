using System.IO.Compression;
using System.Text;
using System.Text.Json;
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

    private void Feed(string catalog, Encoding encoding, string project) {
        _workspace
            .Write("nuget.config", """<configuration><packageSources><clear /><add key="feed" value="feed" /></packageSources></configuration>""")
            .Write("Workspace.slnx", """<Solution><Project Path="app/app.csproj" /></Solution>""")
            .Write("feed/.keep", "")
            .Write("app/app.csproj", TempWorkspace.Project(project));
        File.WriteAllText(_workspace.Located("Directory.Packages.props"), catalog, encoding);
    }

    private void Package(string id, string version, string dependencies = "") {
        using ZipArchive archive = ZipFile.Open(_workspace.Located($"feed/{id}.{version}.nupkg"), ZipArchiveMode.Create);
        using StreamWriter nuspec = new(archive.CreateEntry($"{id}.nuspec").Open());
        nuspec.Write($"""<?xml version="1.0"?><package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"><metadata><id>{id}</id><version>{version}</version><authors>t</authors><description>t</description><dependencies>{dependencies}</dependencies></metadata></package>""");
    }

    // --- [UPGRADE]

    [Theory]
    [InlineData("\n", 0, "<!-- défaut -->1.0.0", "<!-- défaut -->2.0.0")]
    [InlineData("\r\n", 65001, "<![CDATA[ 1.0.0 ]]><!-- défaut -->", "<![CDATA[ 2.0.0 ]]><!-- défaut -->")]
    [InlineData("\r", 1200, "<!-- défaut -->1.0.0", "<!-- défaut -->2.0.0")]
    [InlineData("\n", 0, "1.<!-- défaut -->0.0", "2.0.0<!-- défaut -->")]
    public async Task UpgradeRewritesSelectedValuesAndAlignsRowComments(string newline, int codePage, string property, string upgradedProperty) {
        string catalog = Catalog.Replace("<FakeCVersion>1.0.0", $"<FakeCVersion>{property}", StringComparison.Ordinal).ReplaceLineEndings(newline);
        Encoding encoding = codePage is 0 ? new UTF8Encoding(encoderShouldEmitUTF8Identifier: false) : Encoding.GetEncoding(codePage);
        Feed(catalog, encoding, """<ItemGroup><PackageReference Include="Fake.A" /><PackageReference Include="Fake.B" /><PackageReference Include="Fake.C" /><PackageReference Include="Fake.D" /></ItemGroup>""");
        string solution = _workspace.Located("Workspace.slnx");
        string[] ids = ["Fake.A", "Fake.B", "Fake.C", "Fake.D"];
        string[] versions = ["1.0.0", "1.2.0", "1.10.0", "2.0.0"];
        Array.ForEach(ids, id => Array.ForEach(versions, version => Package(id, version)));
        string file = _workspace.Located("Directory.Packages.props");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        string previewed = await TempWorkspace.RunAsync("", cancellation, "upgrade", solution, "--dry-run");
        byte[] untouched = await File.ReadAllBytesAsync(file, cancellation);
        Assert.Equal([.. encoding.GetPreamble(), .. encoding.GetBytes(catalog)], untouched);
        string applied = await TempWorkspace.RunAsync("", cancellation, "upgrade", solution);
        string expected = catalog
            .Replace("Version = '1.0.0'", "Version = '2.0.0'", StringComparison.Ordinal)
            .Replace("""Version="[1.0.0, 2.0.0)" />""", """Version="[1.10.0, 2.0.0)" />""", StringComparison.Ordinal)
            .Replace("/>    <!-- property row -->", "/> <!-- property row -->", StringComparison.Ordinal)
            .Replace($"<FakeCVersion>{property}</FakeCVersion>", $"<FakeCVersion>{upgradedProperty}</FakeCVersion>", StringComparison.Ordinal);
        byte[] rewritten = await File.ReadAllBytesAsync(file, cancellation);
        Assert.Equal([.. encoding.GetPreamble(), .. encoding.GetBytes(expected)], rewritten);
        Assert.Equal(previewed, applied);
        Assert.Contains("Fake.B: [1.0.0, 2.0.0) -> [1.10.0, 2.0.0)", applied, StringComparison.Ordinal);
        Assert.DoesNotContain("Fake.D", applied, StringComparison.Ordinal);
    }

    [Fact]
    public async Task UpgradeKeepsSharedPinsInLockstepAndRespectsConsumedDependencyRanges() {
        const string Pins = """
            <Project>
              <PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>
              <ItemGroup>
                <PackageVersion Include="Fake.B" Version="1.0.0" />
                <PackageVersion Include="Fake.A;Fake.C" Version="1.0.0" />
              </ItemGroup>
            </Project>
            """;
        const string Expected = """
            <Project>
              <PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>
              <ItemGroup>
                <PackageVersion Include="Fake.B" Version="1.0.0" />
                <PackageVersion Include="Fake.A;Fake.C" Version="1.9.0" />
              </ItemGroup>
            </Project>
            """;
        Feed(Pins, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), """<ItemGroup><PackageReference Include="Fake.A" /><PackageReference Include="Fake.B" /><PackageReference Include="Fake.C" /></ItemGroup>""");
        _workspace.Write("app/packages.lock.json", JsonElement.Parse("""
                { "version": 2, "dependencies": { "net10.0": {
                  "Fake.A": { "type": "Direct", "requested": "[1.0.0, )", "resolved": "1.0.0", "contentHash": "a", "dependencies": { "Fake.B": "[1.0.0, 2.0.0)" } },
                  "Fake.B": { "type": "Direct", "requested": "[1.0.0, )", "resolved": "1.0.0", "contentHash": "b" },
                  "Fake.C": { "type": "Direct", "requested": "[1.0.0, )", "resolved": "1.0.0", "contentHash": "c" }
                } } }
                """).GetRawText());
        const string Dependency = """<group targetFramework="net10.0"><dependency id="Fake.B" version="[1.0.0, 2.0.0)" /></group>""";
        Package("Fake.A", "1.0.0", Dependency);
        Package("Fake.A", "1.9.0", Dependency);
        Package("Fake.A", "2.0.0", Dependency);
        Package("Fake.B", "1.0.0");
        Package("Fake.B", "2.0.0");
        Package("Fake.C", "1.0.0");
        Package("Fake.C", "1.9.0");

        string applied = await TempWorkspace.RunAsync("", TestContext.Current.CancellationToken, "upgrade", _workspace.Located("Workspace.slnx"));

        Assert.Equal(Expected, _workspace.Read("Directory.Packages.props"));
        Assert.Equal("Fake.A, Fake.C: 1.0.0 -> 1.9.0", applied.Trim());
    }
}
