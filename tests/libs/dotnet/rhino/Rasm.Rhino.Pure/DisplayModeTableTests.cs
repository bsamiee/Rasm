using System.Drawing;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document.Files;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.Rhino.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DisplayModeTableTests(Fixtures fixtures) {

    // --- [TECHNICAL_MASK]

    [Fact]
    public void ModeKeyTechnicalComputesBitMasksColorsAndThicknesses() {
        Color edgeColor = Color.FromArgb(12, 34, 56);
        Seq<TechnicalStyle> styles = [
            new(TechnicalLine.Hidden, None, 1),
            new(TechnicalLine.Edges, Some(edgeColor), 3),
            new(TechnicalLine.Intersections, Some(Color.FromArgb(90, 80, 70)), 2),
        ];

        HashMap<ModeKey, ModeValue> keys = ModeKey.Technical(styles);
        Assert.Equal(Some<ModeValue>(new ModeValue.Whole(1 | 2 | 32)), keys.Find(new ModeKey(@"Objects\Technical", "TechnicalMask")));
        Assert.Equal(Some<ModeValue>(new ModeValue.Whole(2 | 32)), keys.Find(new ModeKey(@"Objects\Technical", "TechnicalUsageMask")));
        Assert.Equal(Some<ModeValue>(new ModeValue.Colour(edgeColor)), keys.Find(new ModeKey(@"Objects\Technical", "TEColor")));
        Assert.Equal(Some<ModeValue>(new ModeValue.Whole(3)), keys.Find(new ModeKey(@"Objects\Technical", "TEThickness")));
        Assert.Equal(None, keys.Find(new ModeKey(@"Objects\Technical", "THColor")));
    }

    // --- [MODE_VALUE_CODECS]

    [Fact]
    public async Task ModeValueFormatsAndHoldsEveryCaseIncludingPackagedPaths() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string asset = Path.Combine(folder.FullName, "env.hdr");
        await File.WriteAllTextAsync(asset, "hdr", TestContext.Current.CancellationToken);
        FolderPath package = FolderPath.Of(folder.FullName).ThrowIfFail();
        Guid id = Guid.NewGuid();

        Seq<ModeValue> values = [
            new ModeValue.Flag(Value: true),
            new ModeValue.Flag(Value: false),
            new ModeValue.Whole(-42),
            new ModeValue.Real(1.25f),
            new ModeValue.Colour(Color.FromArgb(200, 10, 20, 30)),
            new ModeValue.Colour(Color.Empty),
            new ModeValue.Id(id),
            new ModeValue.Vector(new Vector3d(1.5, -2.25, 3.75)),
            new ModeValue.Text("Technical Matte"),
            new ModeValue.Packaged("env.hdr"),
        ];

        Assert.All(values, value => {
            string formatted = value.Formatted(Some(package)).ThrowIfFail();
            Assert.True(value.Holds(formatted, Some(package)));
        });
        Assert.Equal("10,20,30", new ModeValue.Colour(Color.FromArgb(200, 10, 20, 30)).Formatted(Some(package)).ThrowIfFail());
        Assert.Equal(asset, new ModeValue.Packaged("env.hdr").Formatted(Some(package)).ThrowIfFail());

        Assert.False(new ModeValue.Flag(Value: true).Holds("maybe", Some(package)));
        Assert.False(new ModeValue.Whole(10).Holds("10.5", Some(package)));
        Assert.True(new ModeValue.Whole(10).Holds("10.0", Some(package)));
        _ = Expect.FailedReason(new ModeValue.Packaged("missing.hdr").Formatted(Some(package)), RhinoReason.Missing);
    }

    // --- [MODE_TABLE_INI]

    [Fact]
    public void ModeTableIniRoundTripsAndComputesOwnedSinceCoversAndHolds() {
        FolderPath package = FolderPath.Of(Path.GetTempPath()).ThrowIfFail();
        Guid modeId = Guid.NewGuid();
        HashMap<ModeKey, ModeValue> declared = HashMap<ModeKey, ModeValue>(
            (ModeKey.s_englishName, new ModeValue.Text("Drafting")),
            (ModeKey.s_order, new ModeValue.Whole(0)),
            (ModeKey.s_derivedFrom, new ModeValue.Id(modeId)),
            (new ModeKey(@"Objects\Shading", "ShadeObjects"), new ModeValue.Flag(Value: true)),
            (new ModeKey(@"Objects\Lines", "LineWidth"), new ModeValue.Whole(2)));

        ModeTable table = ModeTable.Of(declared, Some(package)).ThrowIfFail();
        ModeTable reparsed = ModeTable.Parse(table.Rendered(modeId));
        Assert.Equal(table, reparsed);

        ModeTable owned = table.Owned;
        Assert.False(owned.Rows.ContainsKey(ModeKey.s_order));
        Assert.False(owned.Rows.ContainsKey(ModeKey.s_derivedFrom));
        Assert.True(owned.Rows.ContainsKey(ModeKey.s_englishName));
        Assert.True(table.Covers(owned));
        Assert.False(table.Covers(ModeTable.Empty));
        Assert.True(table.Holds(owned, declared, package));

        ModeTable edited = table.With(new ModeTable(HashMap((new ModeKey(@"Objects\Lines", "LineWidth"), "4"))));
        ModeTable diff = edited.Since(table);
        Assert.Equal(HashMap((new ModeKey(@"Objects\Lines", "LineWidth"), "4")), diff.Rows);
        Assert.False(edited.Covers(owned));
        Assert.False(edited.Holds(owned, declared, package));
    }
}
