using System.Drawing;
using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SectionStyleUsage(int InstanceDefinitions, int Objects, int Layers) {
    public bool InUse => InstanceDefinitions > 0 || Objects > 0 || Layers > 0;
}

public sealed class SectionStyles : Table<SectionStyle> {
    private SectionStyles() { }

    public static SectionStyles Table { get; } = new();

    // --- [ROWS]

    protected override RhinoDocCommonTable<SectionStyle> Host(RhinoDoc doc) => doc.SectionStyles;

    protected override SectionStyle Fresh() => new();

    protected override SectionStyle Copy(SectionStyle live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.SectionStyles.GetUnusedSectionStyleName();

    protected override int Insert(RhinoDoc doc, SectionStyle row) => doc.SectionStyles.Add(row);

    protected override Option<Func<RhinoDoc, SectionStyle, int>> Reference => Some<Func<RhinoDoc, SectionStyle, int>>(static (doc, row) => doc.SectionStyles.AddReferenceSectionStyle(row));

    protected override bool Write(RhinoDoc doc, SectionStyle row, int index) => doc.SectionStyles.Modify(row, index, quiet: true);

    protected override Func<SectionStyle, bool> InUse(RhinoDoc doc) => static row => row.InUse;

    protected override bool Delete(RhinoDoc doc, SectionStyle row) {
        using SectionStyle released = new(row) { HatchIndex = RhinoMath.UnsetIntIndex };
        return (row.HatchIndex == released.HatchIndex || doc.SectionStyles.Modify(released, row.Index, quiet: true)) && doc.SectionStyles.Delete(row.Index, quiet: true);
    }

    protected override Option<Func<RhinoDoc, int>> Unused
        => Some<Func<RhinoDoc, int>>(doc => Live(doc).Filter(static row => !row.IsReference && !row.InUse).Count(row => Delete(doc, row)));

    internal static Func<T, bool> Uses<T>(RhinoDoc doc, Func<SectionStyle, int> reference) where T : ModelComponent {
        HashSet<int> referenced = toHashSet(Table.Live(doc).Map(reference));
        return row => referenced.Contains(row.Index);
    }

    public static IO<SectionStyleUsage> Usage(RhinoDoc doc, ComponentRef<SectionStyle> address)
        => Table.Find(doc, address).Map(row => doc.SectionStyles.InUse(row.Index, out int idefs, out int objects, out int layers)
            ? new SectionStyleUsage(idefs, objects, layers)
            : new SectionStyleUsage(0, 0, 0)).OnMainThread;

    public static IO<Option<Linetype>> CustomBoundaryLinetype(SectionStyle style) => Scopes.Acquired(IO.lift(() => Optional(style.GetBoundaryLinetype())));

    public static IO<(Seq<SectionStyle> Styles, Seq<HatchPattern> Patterns)> ReadFromFile(string path)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(path), RhinoReason.Unqualified, path))
            .Bind(_ => Scopes.Acquired(
                Calls.Accepted(() => {
                    bool ok = SectionStyle.ReadFromFile(path, out SectionStyle[]? styles, out HatchPattern[]? patterns);
                    Seq<SectionStyle> foundStyles = Conversions.Rows(styles);
                    Seq<HatchPattern> foundPatterns = Conversions.Rows(patterns);
                    if (!ok) {
                        Calls.Disposed(foundStyles);
                        Calls.Disposed(foundPatterns);
                    }

                    return (ok, (Styles: foundStyles, Patterns: foundPatterns));
                }),
                static bundle => IO.lift(() => {
                    Calls.Disposed(bundle.Styles);
                    Calls.Disposed(bundle.Patterns);
                })));

    // --- [AUTHORING]

    public static Step<SectionStyle> SetHatch(RhinoDoc doc, ComponentRef<HatchPattern> pattern)
        => Step.Write<SectionStyle>(style => HatchPatterns.Table.Find(doc, pattern).Bind(row => IO.lift(() => { style.HatchIndex = row.Index; })));

    public static Step<SectionStyle> ClearHatch()
        => Step.Set<SectionStyle, int>(static style => style.HatchIndex, static (style, index) => style.HatchIndex = index, RhinoMath.UnsetIntIndex);

    public static Step<SectionStyle> SetBoundary(RhinoDoc doc, LinetypeRef linetype)
        => Step.Write<SectionStyle>(style => linetype is Linetype custom
            ? IO.lift(() => {
                style.BoundaryLinetypeIndex = RhinoMath.UnsetIntIndex;
                style.SetBoundaryLinetype(custom);
            })
            : linetype.Resolve(doc).Bind(index => IO.lift(() => {
                style.RemoveBoundaryLinetype();
                style.BoundaryLinetypeIndex = index;
            })));

    public static Step<SectionStyle> SetBoundary(Seq<Step<Linetype>> linetype)
        => Step.Write<SectionStyle>(style =>
            (from fresh in use(static () => new Linetype())
             from written in Scopes.Retained(fresh, EditStage.InPlace<Linetype>().Apply(fresh, linetype))
             from held in IO.lift(() => {
                 style.BoundaryLinetypeIndex = RhinoMath.UnsetIntIndex;
                 style.SetBoundaryLinetype(written);
             })
             select held).Bracket());

    public static Step<SectionStyle> SetBoundaryPlotWeight(Option<PlotWeight> weight)
        => Step.Set<SectionStyle, Option<PlotWeight>>(static style => PlotWeight.FromSection(style.BoundaryPlotWeightMillimeters),
            static (style, held) => style.BoundaryPlotWeightMillimeters = PlotWeight.ToSection(held), weight);

    public static Step<SectionStyle> SetHatchPlotWeight(Option<PlotWeight> weight)
        => Step.Set<SectionStyle, Option<PlotWeight>>(static style => PlotWeight.FromSection(style.HatchPatternPlotWeightMillimeters),
            static (style, held) => style.HatchPatternPlotWeightMillimeters = PlotWeight.ToSection(held), weight);

    public static RowSpec<SectionStyle> Standard(RhinoDoc doc, LineGroup lines) {
        LineWidth boundary = lines.Stroke(LineRole.Cut).Width;
        return new(StyleSets.Sized("ISO 128 section", boundary), [
            Step.Write<SectionStyle>(static style => IO.lift(() => {
                style.RemoveBoundaryLinetype();
                (style.SectionFillRule, style.BackgroundFillMode, style.BackgroundFillColor, style.BackgroundFillPrintColor) =
                    (ObjectSectionFillRule.ClosedCurves, SectionBackgroundFillMode.Viewport, Color.Empty, Color.Empty);
                (style.BoundaryVisible, style.BoundaryWidthScale, style.BoundaryColor, style.BoundaryPrintColor, style.BoundaryLinetypeIndex) =
                    (true, 1d, Color.Empty, Color.Empty, RhinoMath.UnsetIntIndex);
                (style.HatchScale, style.HatchRotationRadians, style.HatchPatternColor, style.HatchPatternPrintColor) =
                    (1d, 0d, Color.Empty, Color.Empty);
            })),
            SetBoundaryPlotWeight(PlotWeight.Of(boundary)),
            SetHatchPlotWeight(PlotWeight.Of(lines.Stroke(LineRole.Hatching).Width)),
            SetHatch(doc, new ComponentRef<HatchPattern>.ByName(HatchPatterns.Name(lines))),
        ]);
    }
}
