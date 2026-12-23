using System.Text.Json;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentPreferenceTests(Fixtures fixtures) {
    [Fact]
    public async Task RestoringTheDefaultRemovesOnlyThatOverrideFromTheSavedModel() {
        string path = await fixtures.PathAsync("settings.3dm");
        const string Section = nameof(DocumentPreferenceTests);
        Key.Named exposure = new("Exposure");
        Key.Named contrast = new("Contrast");
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from seeded in IO.lift(() => doc.Strings.SetString(Section, exposure.Identifier, "19"))
            let source = new PreferenceSource.Document(doc, KeyName.Validated(Section).ThrowIfFail())
            from changed in Preference.Of(source, contrast, 0).Write(-7)
            from reset in Preference.Of(source, exposure, 0).Write(0)
            from saved in RhinoHost.Write(doc, path)
            select saved));

        using File3dm model = File3dm.Read(path);
        Assert.NotNull(model);
        Assert.Equal(contrast.Identifier, Assert.Single(model.Strings.GetEntryNames(Section)));
        Assert.Equal(-7, JsonSerializer.Deserialize<int>(model.Strings.GetValue(Section, contrast.Identifier)));
    }

    [Fact]
    public async Task ACorruptOverrideCannotBeSilentlyReplacedWithTheFallback() {
        const string Section = nameof(DocumentPreferenceTests);
        Key.Named exposure = new("Exposure");
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(RhinoHost.Headless(doc =>
            from seeded in IO.lift(() => doc.Strings.SetString(Section, exposure.Identifier, "{"))
            let source = new PreferenceSource.Document(doc, KeyName.Validated(Section).ThrowIfFail())
            from value in Preference.Of(source, exposure, 0).Read
            select value), RhinoReason.Unreadable);
        Assert.Equal(exposure.Identifier, failure.Subject);
    }
}
