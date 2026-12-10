using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Drafting;

namespace Rasm.Core.Benchmarks.Drafting;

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

    private static readonly ImmutableArray<(string Text, bool ExpectValid)> s_scaleInputs = BuildScaleInputs(5_000);
    private static readonly ImmutableArray<HashMap<TitleField, string>> s_validBlocks = BuildTitleBlocks(2_500, invalidEvery: 0);
    private static readonly ImmutableArray<HashMap<TitleField, string>> s_mixedBlocks = BuildTitleBlocks(2_500, invalidEvery: 4);

    [GlobalSetup]
    public void VerifyOracles() {
        int easyFrames = CompileSheetFramesAndZones(count: 50);
        int hardFrames = CompileSheetFramesAndZones(count: 2_500);
        DigestValidator.RequireEqual("Drafting.SheetFrames.Ratio", easyFrames * 50, hardFrames);

        int easyScales = ParseAndResolveScales(count: 50);
        int hardScales = ParseAndResolveScales(count: 5_000);
        DigestValidator.Require("Drafting.Scales.Sensitivity", hardScales > easyScales * 20);

        int validCount = ValidateTitleBlocks(count: 50, mixedInvalid: false);
        int mixedCount = ValidateTitleBlocks(count: 50, mixedInvalid: true);
        DigestValidator.Require("Drafting.TitleBlocks.ValidVsInvalid", validCount > mixedCount && mixedCount > 0);
        DigestValidator.Require("Drafting.LinePatterns.Positive", ResolveLinePatterns(count: 50) > 0d);
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(50)]
    [Arguments(2_500)]
    public int CompileSheetFramesAndZones(int count) {
        int marks = 0;
        for (int index = 0; index < count; index++) {
            Sheet sheet = s_sheets[index % s_sheets.Count];
            marks += sheet.Frame.Count;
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
            (string text, bool _) = s_scaleInputs[index];
            Fin<DrawingScale> parsed = DrawingScale.Parse(text);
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
    [Arguments(50, false)]
    [Arguments(2_500, false)]
    [Arguments(2_500, true)]
    public int ValidateTitleBlocks(int count, bool mixedInvalid) {
        ImmutableArray<HashMap<TitleField, string>> blocks = mixedInvalid ? s_mixedBlocks : s_validBlocks;
        int accepted = 0;
        for (int index = 0; index < count; index++) {
            Fin<TitleBlock> validated = TitleBlock.Validated(s_isoFields, RevisionAlphabet.Iso, blocks[index]);
            if (validated.IsSucc)
                accepted++;
        }
        return accepted;
    }

    // --- [GENERATORS]

    private static ImmutableArray<(string Text, bool ExpectValid)> BuildScaleInputs(int count) {
        string[] validScales = ["1:1", "1:2", "1:5", "1:10", "1:20", "1:50", "1:100", "1:200", "2:1", "5:1"];
        string[] invalidScales = ["0:100", "1:0", "invalid", "1:2:3", ":50"];
        ImmutableArray<(string, bool)>.Builder builder = ImmutableArray.CreateBuilder<(string, bool)>(count);
        for (int index = 0; index < count; index++) {
            bool valid = index % 5 is not 0;
            builder.Add(valid
                ? (validScales[index % validScales.Length], true)
                : (invalidScales[index % invalidScales.Length], false));
        }
        return builder.MoveToImmutable();
    }

    private static ImmutableArray<HashMap<TitleField, string>> BuildTitleBlocks(int count, int invalidEvery) {
        string[] revisions = ["A", "B", "C", "AA", "AB", "AC"];
        ImmutableArray<HashMap<TitleField, string>>.Builder builder = ImmutableArray.CreateBuilder<HashMap<TitleField, string>>(count);
        for (int index = 0; index < count; index++) {
            bool corrupt = invalidEvery > 0 && index % invalidEvery is 0;
            builder.Add(HashMap<TitleField, string>(
                (TitleField.Iso7200.LegalOwner, "Rasm Architectural Studio"),
                (TitleField.Iso7200.IdentificationNumber, string.Create(CultureInfo.InvariantCulture, $"A-{index:D5}")),
                (TitleField.Iso7200.RevisionIndex, corrupt ? "O0" : revisions[index % revisions.Length]),
                (TitleField.Iso7200.DateOfIssue, corrupt ? "not-a-date" : "2026-12-10"),
                (TitleField.Iso7200.SegmentNumber, string.Create(CultureInfo.InvariantCulture, $"{(index % 40) + 1}")),
                (TitleField.Iso7200.Title, "North Facade Section"),
                (TitleField.Iso7200.ApprovalPerson, "Lead Architect"),
                (TitleField.Iso7200.Creator, "BIM Pipeline"),
                (TitleField.Iso7200.DocumentType, "Construction Drawing"),
                (TitleField.Custom.ProjectName, "Pavilion West")));
        }
        return builder.MoveToImmutable();
    }
}
