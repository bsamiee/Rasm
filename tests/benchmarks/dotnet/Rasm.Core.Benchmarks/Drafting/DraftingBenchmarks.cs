using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Drafting;

namespace Rasm.Core.Benchmarks.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TitleBlockCorpus { Valid = 0, MixedInvalid = 1 }

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Drafting")]
public class DraftingBenchmarks {

    // --- [FIXTURES]

    private static readonly Seq<Sheet> s_sheets = [
        new(SheetSize.Standard.A4, SheetOrientation.Portrait, DraftingConvention.Iso),
        new(SheetSize.Standard.A1, SheetOrientation.Landscape, DraftingConvention.Iso),
        new(SheetSize.Standard.A0, SheetOrientation.Landscape, DraftingConvention.Iso),
        new(SheetSize.Standard.AnsiD, SheetOrientation.Landscape, DraftingConvention.Asme),
        new(SheetSize.Standard.ArchE, SheetOrientation.Landscape, DraftingConvention.Ncs),
    ];

    private static readonly Seq<TitleField> s_isoFields = [
        TitleField.Iso7200.LegalOwner,
        TitleField.Iso7200.IdentificationNumber,
        TitleField.Iso7200.RevisionIndex,
        TitleField.Iso7200.DateOfIssue,
        TitleField.Iso7200.SegmentNumber,
        TitleField.Iso7200.Title,
        TitleField.Iso7200.ApprovalPerson,
        TitleField.Iso7200.Creator,
        TitleField.Iso7200.DocumentType,
        TitleField.Custom.ProjectName,
    ];

    private static readonly ImmutableArray<string> s_scaleInputs = BuildScaleInputs(5_000);
    private static readonly Seq<DrawingScale> s_letteringScales = ScaleSeries.Iso5455.Members;
    private static readonly ImmutableArray<string> s_names = [.. Range(1, 2_500).Select(static index => string.Create(CultureInfo.InvariantCulture, $"P-O-Z-1-D-A-{index}"))];
    private static readonly ImmutableArray<HashMap<TitleField, string>> s_validBlocks = BuildTitleBlocks(2_500, invalidEvery: 0);
    private static readonly ImmutableArray<HashMap<TitleField, string>> s_mixedBlocks = BuildTitleBlocks(2_500, invalidEvery: 4);

    [GlobalSetup]
    public void VerifyOracles() {
        double easyFrames = CompileSheetFramesAndZones(count: 50);
        double hardFrames = CompileSheetFramesAndZones(count: 2_500);
        DigestValidator.Require("Drafting.SheetFrames.Ratio", easyFrames > 0d && double.Abs((hardFrames / easyFrames) - 50d) < 1e-6d);

        int easyScales = ParseAndResolveScales(count: 50);
        int hardScales = ParseAndResolveScales(count: 5_000);
        DigestValidator.Require("Drafting.Scales.Sensitivity", hardScales > easyScales * 20);

        int validCount = ValidateTitleBlocks(50, TitleBlockCorpus.Valid);
        int mixedCount = ValidateTitleBlocks(50, TitleBlockCorpus.MixedInvalid);
        DigestValidator.Require("Drafting.TitleBlocks.ValidVsInvalid", validCount > mixedCount && mixedCount > 0);
        DigestValidator.Require("Drafting.LinePatterns.Positive", ResolveLinePatterns(count: 50) > 0d);
        double easyLettering = ResolveLetteringMetrics(50);
        double hardLettering = ResolveLetteringMetrics(2_500);
        DigestValidator.Require("Drafting.Lettering.Sensitivity", easyLettering > 0d && hardLettering > easyLettering * 20d);
        DigestValidator.RequireEqual("Drafting.Names.Easy", 50L * 51 * 101 / 6, ParseAndOrderNames(50));
        DigestValidator.RequireEqual("Drafting.Names.Hard", 2_500L * 2_501 * 5_001 / 6, ParseAndOrderNames(2_500));
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(50)]
    [Arguments(2_500)]
    public double CompileSheetFramesAndZones(int count) {
        double marks = 0d;
        for (int index = 0; index < count; index++) {
            Sheet sheet = s_sheets[index % s_sheets.Count];
            marks += sheet.Frame.Fold(0d, static (sum, mark) => sum + mark.Switch(
                stroke: static stroke => stroke.Points.Fold(0d, static (points, point) => points + (double)point.X.Millimeters + (double)point.Y.Millimeters),
                label: static label => (double)label.Center.X.Millimeters + (double)label.Center.Y.Millimeters + (double)label.Height.Millimeters));
            PaperRectangle field = sheet.Field;
            Length x = field.Left + ((field.Right - field.Left) * (((index % 17) + 1) / 18m));
            Length y = field.Bottom + ((field.Top - field.Bottom) * (((index % 13) + 1) / 14m));
            if (sheet.Locate(x, y).IsSome)
                marks++;
        }
        return marks;
    }

    [Benchmark]
    [Arguments(50)]
    [Arguments(5_000)]
    public int ParseAndResolveScales(int count) {
        int resolved = 0;
        for (int index = 0; index < count; index++) {
            Fin<DrawingScale> parsed = DrawingScale.Parse(s_scaleInputs[index]);
            if (parsed.IsSucc)
                resolved++;
            if (ScaleSeries.Iso5455.Nearest(1d / ((index % 200) + 1), tolerance: 0.25d).IsSome)
                resolved++;
        }
        return resolved;
    }

    [Benchmark]
    [Arguments(50)]
    [Arguments(5_000)]
    public double ResolveLinePatterns(int count) {
        double totalMillimeters = 0d;
        for (int index = 0; index < count; index++) {
            LineGroup group = LineGroup.Items[index % LineGroup.Items.Count];
            LineRole role = LineRole.Items[index % LineRole.Items.Count];
            LineType type = LineType.Items[index % LineType.Items.Count];
            LineCap cap = index % 2 is 0 ? LineCap.Butt : LineCap.Round;
            LineWidth width = group.Width(role.Weight);
            totalMillimeters += type.Pattern(width, cap).Fold(0d, static (sum, seg) => sum + double.Abs((double)seg.Millimeters));
        }
        return totalMillimeters;
    }

    [Benchmark]
    [Arguments(50, TitleBlockCorpus.Valid)]
    [Arguments(2_500, TitleBlockCorpus.Valid)]
    [Arguments(2_500, TitleBlockCorpus.MixedInvalid)]
    public int ValidateTitleBlocks(int count, TitleBlockCorpus corpus) {
        ImmutableArray<HashMap<TitleField, string>> blocks = corpus is TitleBlockCorpus.MixedInvalid ? s_mixedBlocks : s_validBlocks;
        int accepted = 0;
        for (int index = 0; index < count; index++) {
            Fin<TitleBlock> validated = TitleBlock.Validated(s_isoFields, RevisionAlphabet.Iso, blocks[index]);
            if (validated.IsSucc)
                accepted++;
        }
        return accepted;
    }

    [Benchmark]
    [Arguments(50)]
    [Arguments(2_500)]
    public double ResolveLetteringMetrics(int count) =>
        Range(0, count).Sum(static index => {
            Sheet sheet = s_sheets[index % s_sheets.Count];
            StyleMetrics metrics = new(sheet.Size, sheet.Convention, s_letteringScales[index % s_letteringScales.Count]);
            return (double)(metrics.Height + metrics.LineThickness + metrics.LowercaseHeight + metrics.CharacterSpacing + metrics.BaselineSpacing + metrics.Resolution + metrics.TerminatorLength + metrics.ExtensionOvershoot + metrics.ExtensionGap + metrics.DimensionLineSpacing + metrics.ReferenceLineLength).Millimeters;
        });

    [Benchmark]
    [Arguments(50)]
    [Arguments(2_500)]
    public long ParseAndOrderNames(int count) {
        Seq<(int Sheet, StandardName Number)> names = toSeq(Range(0, count).Reverse()).Map(static index => (index, StandardName.From(NamingStandard.Iso19650, s_names[index]).ThrowIfFail())).Strict();
        return StandardName.Positions(names).Fold(0L, static (sum, position) => sum + ((long)(position.Sheet + 1) * position.Ordinal));
    }

    // --- [GENERATORS]

    private static ImmutableArray<string> BuildScaleInputs(int count) {
        string[] validScales = ["1:1", "1:2", "1:5", "1:10", "1:20", "1:50", "1:100", "1:200", "2:1", "5:1"];
        string[] invalidScales = ["0:100", "1:0", "invalid", "1:2:3", ":50"];
        return [.. Range(0, count).Select(index => index % 5 is 0 ? invalidScales[index / 5 % invalidScales.Length] : validScales[index % validScales.Length])];
    }

    private static ImmutableArray<HashMap<TitleField, string>> BuildTitleBlocks(int count, int invalidEvery) {
        string[] revisions = ["A", "B", "C", "AA", "AB", "AC"];
        return [.. Range(0, count).Select(index => {
            bool corrupt = invalidEvery > 0 && index % invalidEvery is 0;
            return HashMap<TitleField, string>(
                (TitleField.Iso7200.LegalOwner, "Rasm Architectural Studio"),
                (TitleField.Iso7200.IdentificationNumber, string.Create(CultureInfo.InvariantCulture, $"A-{index:D5}")),
                (TitleField.Iso7200.RevisionIndex, corrupt ? "O0" : revisions[index % revisions.Length]),
                (TitleField.Iso7200.DateOfIssue, corrupt ? "not-a-date" : "2026-12-10"),
                (TitleField.Iso7200.SegmentNumber, ((index % 40) + 1).ToString(CultureInfo.InvariantCulture)),
                (TitleField.Iso7200.Title, "North Facade Section"),
                (TitleField.Iso7200.ApprovalPerson, "Lead Architect"),
                (TitleField.Iso7200.Creator, "BIM Pipeline"),
                (TitleField.Iso7200.DocumentType, "Construction Drawing"),
                (TitleField.Custom.ProjectName, "Pavilion West"));
        })];
    }
}
