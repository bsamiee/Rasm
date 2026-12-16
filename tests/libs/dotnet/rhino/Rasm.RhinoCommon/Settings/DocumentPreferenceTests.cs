using System.Text.Json;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Settings;

public sealed class DocumentPreferenceTests(Fixtures fixtures) {
    [Fact]
    public async Task RestoringTheDefaultRemovesOnlyThatOverrideFromTheSavedModel() {
        string path = await fixtures.PathAsync("settings.3dm");
        string section = nameof(DocumentPreferenceTests);
        Key.Named exposure = new("Exposure");
        Key.Named contrast = new("Contrast");
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from seeded in IO.lift(() => doc.Strings.SetString(section, exposure.Identifier, "19"))
            let source = new PreferenceSource.Document(doc, KeyName.Validated(section).ThrowIfFail())
            from changed in Preference.Of(source, contrast, 0).Write(-7)
            from reset in Preference.Of(source, exposure, 0).Write(0)
            from saved in RhinoHost.Write(doc, path)
            select saved));

        using File3dm model = File3dm.Read(path);
        Assert.Equal(contrast.Identifier, Assert.Single(model.Strings.GetEntryNames(section)));
        Assert.Equal(-7, JsonSerializer.Deserialize<int>(model.Strings.GetValue(section, contrast.Identifier)));
    }

    [Fact]
    public async Task ACorruptOverrideCannotBeSilentlyReplacedWithTheFallback() {
        string section = nameof(DocumentPreferenceTests);
        Key.Named exposure = new("Exposure");
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(RhinoHost.Headless(doc =>
            from seeded in IO.lift(() => doc.Strings.SetString(section, exposure.Identifier, "{"))
            let source = new PreferenceSource.Document(doc, KeyName.Validated(section).ThrowIfFail())
            from value in Preference.Of(source, exposure, 0).Read
            select value), RhinoReason.Unreadable);
        Assert.Equal(exposure.Identifier, failure.Subject);
    }
}
