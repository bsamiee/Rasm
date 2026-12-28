using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.ApplicationSettings;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SchemeTests {
    [Fact]
    public async Task ASchemeStoredInAnyCasingIsListedAndTheActiveOneOnce() {
        string name = Guid.NewGuid().ToString("N");
        (Seq<Scheme> installed, Scheme active) = await RhinoHost.RunAsync((
            from folder in IO.lift(static () => Directory.CreateDirectory(Path.Join(FileSettings.GetDataFolder(currentUser: true), "settings")))
            from stored in use(IO.lift(() => {
                string path = Path.Join(folder.FullName, $"settings-sCheme__{name}.xml");
                File.WriteAllText(path, "<settings />");
                return path;
            }), static path => IO.lift(() => File.Delete(path)))
            from rows in Scheme.Installed
            select (rows, Scheme.TryCreate(RhinoApp.SchemeName, out Scheme? current) ? current : Scheme.Default)).Bracket().OnMainThread);

        Assert.Single(installed, scheme => scheme == Scheme.Create(name.ToUpperInvariant()));
        Assert.Single(installed, scheme => scheme == active);
    }
}
