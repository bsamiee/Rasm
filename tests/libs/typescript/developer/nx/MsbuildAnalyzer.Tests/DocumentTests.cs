using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class DocumentWorkspace() : Analyzed(
        ("docs/Inside/Inside.csproj", Documents("openapi")),
        ("docs/Above/Above.csproj", Documents("$(MSBuildProjectDirectory)/../../contracts/Above")),
        ("docs/Equals/Equals.csproj", Documents("openapi", "--file-name=PublicApi")),
        ("docs/Quoted/Quoted.csproj", Documents("openapi", "--file-name &quot;Public-Api_v2&quot;")),
        ("docs/Off/Off.csproj", TempWorkspace.Project("<PropertyGroup><OpenApiGenerateDocumentsOnBuild>false</OpenApiGenerateDocumentsOnBuild><OpenApiDocumentsDirectory>openapi</OpenApiDocumentsDirectory></PropertyGroup>")),
        ("docs/Outside/Outside.csproj", Documents("$(MSBuildProjectDirectory)/../../../../outside-workspace/openapi")),
        ("docs/Restore/Restore.csproj", Documents("obj/")),
        ("docs/Output/Output.csproj", Documents("bin/$(Configuration)/$(TargetFramework)/openapi")),
        ("docs/Selected/Selected.csproj", TempWorkspace.Project("""
            <PropertyGroup><OpenApiDocumentsDirectory>contracts/$(Configuration)</OpenApiDocumentsDirectory><OpenApiGenerateDocumentsOnBuild>false</OpenApiGenerateDocumentsOnBuild></PropertyGroup>
            <PropertyGroup Condition="'$(Configuration)' == 'Release'"><OpenApiGenerateDocumentsOnBuild>true</OpenApiGenerateDocumentsOnBuild><OpenApiGenerateDocumentsOptions>--file-name Partner</OpenApiGenerateDocumentsOptions></PropertyGroup>
            """)),
        ("docs/Plain/Plain.csproj", TempWorkspace.Project())
) {
    private static string Documents(string directory, params ReadOnlySpan<string> options)
        => TempWorkspace.Project($"<PropertyGroup><OpenApiDocumentsDirectory>{directory}</OpenApiDocumentsDirectory><OpenApiGenerateDocumentsOptions>{string.Join(' ', options)}</OpenApiGenerateDocumentsOptions></PropertyGroup>");
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentTests(DocumentWorkspace analyzed) : IClassFixture<DocumentWorkspace> {
    [Theory]
    [InlineData("Inside", "docs/Inside/openapi/Inside.json", "docs/Inside/openapi/Inside_*.json")]
    [InlineData("Above", "contracts/Above/Above.json", "contracts/Above/Above_*.json")]
    [InlineData("Equals", "docs/Equals/openapi/PublicApi.json", "docs/Equals/openapi/PublicApi_*.json")]
    [InlineData("Quoted", "docs/Quoted/openapi/Public-Api_v2.json", "docs/Quoted/openapi/Public-Api_v2_*.json")]
    public void DocumentOutputsIncludeTheDefaultAndNamedDocumentsInTheirEvaluatedFolder(string project, params string[] documents) {
        Node node = analyzed.Node($"docs/{project}/{project}.csproj");

        Assert.Equal(documents, node.Evaluated.Documents, StringComparer.Ordinal);
        Assert.Equal(documents, Assert.Single(node.Declared, static mode => mode.Configuration.Equals("Release", StringComparison.Ordinal)).Documents, StringComparer.Ordinal);
    }

    [Theory]
    [InlineData("Off")]
    [InlineData("Outside")]
    [InlineData("Restore")]
    [InlineData("Output")]
    [InlineData("Plain")]
    public void DocumentGlobsExcludeDisabledGenerationAndDirectoriesOwnedByOtherOutputs(string project) {
        Node node = analyzed.Node($"docs/{project}/{project}.csproj");

        Assert.Empty(node.Evaluated.Documents);
        Assert.Empty(Assert.Single(node.Declared, static mode => mode.Configuration.Equals("Release", StringComparison.Ordinal)).Documents);
    }

    [Fact]
    public void ReleaseDocumentOptionsDoNotRegisterDebugOutputs() {
        Node node = analyzed.Node("docs/Selected/Selected.csproj");

        Assert.Empty(node.Evaluated.Documents);
        Assert.Equal(
            ["docs/Selected/contracts/Release/Partner.json", "docs/Selected/contracts/Release/Partner_*.json"],
            Assert.Single(node.Declared, static mode => mode.Configuration.Equals("Release", StringComparison.Ordinal)).Documents,
            StringComparer.Ordinal);
    }
}
