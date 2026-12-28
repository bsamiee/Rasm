using System.Text.Json;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentPreferenceTests(Fixtures fixtures) {
    private const string Section = nameof(DocumentPreferenceTests);
    private static readonly Key.Named s_exposure = new("Exposure");
    private static readonly Key.Named s_contrast = new("Contrast");

    private static Preference<int> Stored(RhinoDoc doc, Key key) => Preference.Of(PreferenceSource.Of(doc, KeyName.Validated(Section).ThrowIfFail()), key, 0);

    [Fact]
    public async Task RestoringTheDefaultRemovesOnlyThatOverrideFromTheSavedModel() {
        string path = await fixtures.PathAsync("settings.3dm");
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from seeded in IO.lift(() => doc.Strings.SetString(Section, s_exposure.Identifier, "19"))
            from changed in Stored(doc, s_contrast).Write(-7)
            from reset in Stored(doc, s_exposure).Write(0)
            from saved in RhinoHost.Write(doc, path)
            select saved));

        using File3dm model = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(s_contrast.Identifier, Assert.Single(model.Strings.GetEntryNames(Section)));
        Assert.Equal(-7, JsonSerializer.Deserialize<int>(model.Strings.GetValue(Section, s_contrast.Identifier)));
    }

    [Fact]
    public async Task ACorruptOverrideCannotBeSilentlyReplacedWithTheFallback() {
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(RhinoHost.Headless(static doc =>
            from seeded in IO.lift(() => doc.Strings.SetString(Section, s_exposure.Identifier, "{"))
            from value in Stored(doc, s_exposure).Read
            select value), RhinoReason.Unreadable);
        Assert.Equal(s_exposure.Identifier, failure.Subject);
    }
}
