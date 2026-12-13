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
        Color edge = Color.FromArgb(12, 34, 56);
        Color intersection = Color.FromArgb(90, 80, 70);
        HashMap<ModeKey, ModeValue> keys = ModeKey.Technical([
            new(TechnicalLine.Hidden, None, 1),
            new(TechnicalLine.Edges, Some(edge), 3),
            new(TechnicalLine.Intersections, Some(intersection), 2),
        ]);

        Assert.Equal(HashMap<ModeKey, ModeValue>(
            (new(@"Objects\Technical", "TechnicalMask"), new ModeValue.Whole(1 | 2 | 32)),
            (new(@"Objects\Technical", "TechnicalUsageMask"), new ModeValue.Whole(2 | 32)),
            (new(@"Objects\Technical", "THThickness"), new ModeValue.Whole(1)),
            (new(@"Objects\Technical", "TEColor"), new ModeValue.Colour(edge)),
            (new(@"Objects\Technical", "TEThickness"), new ModeValue.Whole(3)),
            (new(@"Objects\Technical", "TIColor"), new ModeValue.Colour(intersection)),
            (new(@"Objects\Technical", "TIThickness"), new ModeValue.Whole(2))), keys);
    }

    // --- [MODE_VALUE_CODECS]

    [Fact]
    public void ModeValuesRoundTripTheirDisplayText() {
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
        ];

        Assert.All(values, static row => {
            Assert.Equal(row.Host, row.Value.Formatted(None).ThrowIfFail());
            Assert.True(row.Value.Holds(row.Host, None));
        });
        Assert.False(new ModeValue.Flag(Value: true).Holds("maybe", None));
        Assert.False(new ModeValue.Whole(10).Holds("10.5", None));
        Assert.True(new ModeValue.Whole(10).Holds("10.0", None));
    }

    [Fact]
    public async Task PackagedPathsResolveOnlyExistingAssets() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        Option<FolderPath> package = Some(FolderPath.Of(folder.FullName).ThrowIfFail());
        ModeValue.Packaged value = new("env.hdr");
        string asset = Path.Join(folder.FullName, value.Path);
        _ = Expect.FailedReason(value.Formatted(package), RhinoReason.Missing);
        await File.WriteAllTextAsync(asset, "hdr", TestContext.Current.CancellationToken);
        Assert.Equal(asset, value.Formatted(package).ThrowIfFail());
        Assert.True(value.Holds(asset, package));
        Assert.False(value.Holds(value.Path, package));
    }

    public static TheoryData<string> InvalidColours => [
        .. Seq("-1", "256", "NaN", "Infinity", "-Infinity")
            .Bind(static channel => Seq($"{channel},20,30", $"10,{channel},30", $"10,20,{channel}")),
        "10.5,20,30", "10,20.5,30", "10,20,30.5",
    ];

    [Theory]
    [MemberData(nameof(InvalidColours))]
    public void ModeValueColourRejectsNonByteChannelsWithoutThrowing(string host)
        => Assert.False(new ModeValue.Colour(Color.FromArgb(10, 20, 30)).Holds(host, None));

    // --- [MODE_TABLE_INI]

    [Fact]
    public void IniRoundTripPreservesMetadataButOnlyOwnedSettingsAffectCoverage() {
        FolderPath package = FolderPath.Of(Path.GetTempPath()).ThrowIfFail();
        Guid modeId = Guid.NewGuid();
        ModeKey width = new(@"Objects\Lines", "LineWidth");
        HashMap<ModeKey, ModeValue> declared = HashMap<ModeKey, ModeValue>(
            (ModeKey.s_englishName, new ModeValue.Text("Drafting")),
            (ModeKey.s_order, new ModeValue.Whole(0)),
            (ModeKey.s_derivedFrom, new ModeValue.Id(modeId)),
            (new ModeKey(@"Objects\Shading", "ShadeObjects"), new ModeValue.Flag(Value: true)),
            (width, new ModeValue.Whole(2)));

        ModeTable table = ModeTable.Of(declared, Some(package)).ThrowIfFail();
        Assert.Equal(table, ModeTable.Parse(table.Rendered(modeId)));
        Assert.Equal(table.Rows.Remove(ModeKey.s_order).Remove(ModeKey.s_derivedFrom), table.Owned.Rows);
        Assert.True(table.Covers(table.Owned));
        Assert.False(table.Covers(ModeTable.Unconfigured));
        Assert.True(table.Holds(table.Owned, declared, package));

        ModeTable edited = table.With(new(HashMap((width, "4"))));
        ModeTable renamed = edited.With(new(HashMap((ModeKey.s_order, "5"), (ModeKey.s_englishName, "Ink"))));
        Assert.Equal(HashMap((width, "4")), renamed.Since(table).Rows);
        Assert.False(edited.Covers(table.Owned));
        Assert.False(edited.Holds(table.Owned, declared, package));
    }
}
