using System.Drawing;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Document.Files;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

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
        Guid id = new(0x1e2fd83fu, 0xa0dc, 0x4b2e, 0x9d, 0x26, 0x49, 0xa8, 0xdb, 0xef, 0xce, 0x6f);

        Seq<(ModeValue Value, string Host)> values = [
            (new ModeValue.Flag(Value: true), "y"),
            (new ModeValue.Flag(Value: false), "n"),
            (new ModeValue.Whole(-42), "-42"),
            (new ModeValue.Real(1.25f), "1.25"),
            (new ModeValue.Colour(Color.FromArgb(200, 10, 20, 30)), "10,20,30"),
            (new ModeValue.Colour(Color.FromArgb(0, 255, 128)), "0,255,128"),
            (new ModeValue.Colour(Color.Empty), "-1"),
            (new ModeValue.Id(id), "1e2fd83f-a0dc-4b2e-9d26-49a8dbefce6f"),
            (new ModeValue.Vector(new Vector3d(1.5, -2.25, 3.75)), "1.5,-2.25,3.75"),
            (new ModeValue.Text("Technical Matte"), "Technical Matte"),
            (new ModeValue.Packaged("env.hdr"), asset),
        ];

        Assert.All(values, row => {
            Assert.Equal(row.Host, row.Value.Formatted(Some(package)).ThrowIfFail());
            Assert.True(row.Value.Holds(row.Host, Some(package)));
        });

        Assert.False(new ModeValue.Flag(Value: true).Holds("maybe", Some(package)));
        Assert.False(new ModeValue.Whole(10).Holds("10.5", Some(package)));
        Assert.True(new ModeValue.Whole(10).Holds("10.0", Some(package)));
        _ = Expect.FailedReason(new ModeValue.Packaged("missing.hdr").Formatted(Some(package)), RhinoReason.Missing);
    }

    [Theory]
    [InlineData("-1,20,30")]
    [InlineData("256,20,30")]
    [InlineData("10,-1,30")]
    [InlineData("10,256,30")]
    [InlineData("10,20,-1")]
    [InlineData("10,20,256")]
    [InlineData("10.5,20,30")]
    [InlineData("10,20.5,30")]
    [InlineData("10,20,30.5")]
    [InlineData("NaN,20,30")]
    [InlineData("10,Infinity,30")]
    public void ModeValueColourRejectsNonByteChannelsWithoutThrowing(string host)
        => Assert.False(new ModeValue.Colour(Color.FromArgb(10, 20, 30)).Holds(host, None));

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
        Assert.False(table.Covers(ModeTable.Unconfigured));
        Assert.True(table.Holds(owned, declared, package));

        ModeTable edited = table.With(new ModeTable(HashMap((new ModeKey(@"Objects\Lines", "LineWidth"), "4"))));
        ModeTable diff = edited.Since(table);
        Assert.Equal(HashMap((new ModeKey(@"Objects\Lines", "LineWidth"), "4")), diff.Rows);
        Assert.False(edited.Covers(owned));
        Assert.False(edited.Holds(owned, declared, package));
    }
}
