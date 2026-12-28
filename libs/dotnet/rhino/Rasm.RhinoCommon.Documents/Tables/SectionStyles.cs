using System.ComponentModel;
using System.Drawing;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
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

    protected internal override Func<SectionStyle, bool> InUse(RhinoDoc doc) => static row => row.InUse;

    protected override bool Delete(RhinoDoc doc, SectionStyle row) {
        using SectionStyle released = new(row) { HatchIndex = RhinoMath.UnsetIntIndex };
        return (row.HatchIndex == released.HatchIndex || doc.SectionStyles.Modify(released, row.Index, quiet: true)) && doc.SectionStyles.Delete(row.Index, quiet: true);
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

    // --- [CONTENT]

    protected override Seq<(Func<SectionStyle, object?> Read, Func<SectionStyle, Step<SectionStyle>> Take)> Contents
        => [Nested(static row => row.GetBoundaryLinetype(), static (row, linetype) => row.SetBoundaryLinetype(linetype))];

    // --- [AUTHORING]

    public static Step<SectionStyle> SetHatch(RhinoDoc doc, ComponentRef<HatchPattern> pattern)
        => Step.Write<SectionStyle>(style => HatchPatterns.Table.Find(doc, pattern).Bind(row => IO.lift(() => { style.HatchIndex = row.Index; })));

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

    public static RowSpec<SectionStyle> Standard(RhinoDoc doc, LineGroup lines)
        => Drawn(doc, StyleSets.Sized("ISO 128 section", lines.Stroke(LineRole.HatchedCut).Width), lines, lines.Stroke(LineRole.HatchedCut), HatchPatterns.Name(lines));

    [Description("How a material is cut in these drawings. An object wears one style in every detail, so the style takes the largest scale the material is hatched at, and keeps its name when a scale changes")]
    public static RowSpec<SectionStyle> Standard(RhinoDoc doc, SectionMaterial material, Seq<StyleMetrics> drawings) {
        Seq<StyleMetrics> finest = toSeq(drawings.OrderByDescending(static style => style.Scale)).Strict();
        Option<StyleMetrics> hatched = finest.Find(style => HatchPatterns.Standard(material, style).IsSome);
        StyleMetrics chosen = hatched.IfNone(() => finest[0]);
        return Drawn(doc, material.Name, chosen.Lines, material.Poche(chosen).Outline, hatched.Map(style => HatchPatterns.Name(material, style.Scale)));
    }

    private static RowSpec<SectionStyle> Drawn(RhinoDoc doc, string name, LineGroup lines, StrokeStyle boundary, Option<string> hatch)
        => new(name, [
            Step.Write<SectionStyle>(static style => IO.lift(() => {
                style.RemoveBoundaryLinetype();
                (style.SectionFillRule, style.BackgroundFillMode, style.BackgroundFillColor, style.BackgroundFillPrintColor) =
                    (ObjectSectionFillRule.ClosedCurves, SectionBackgroundFillMode.Viewport, Color.Transparent, Color.Transparent);
                (style.BoundaryVisible, style.BoundaryWidthScale, style.BoundaryColor, style.BoundaryPrintColor, style.BoundaryLinetypeIndex) =
                    (true, 1d, Color.Transparent, Color.Transparent, RhinoMath.UnsetIntIndex);
                (style.HatchScale, style.HatchRotationRadians, style.HatchPatternColor, style.HatchPatternPrintColor) =
                    (1d, 0d, Color.Transparent, Color.Transparent);
            })),
            Step.Set(static (SectionStyle style) => style.BoundaryPlotWeightMillimeters, PlotWeight.ToSection(PlotWeight.Of(boundary.Width))),
            Step.Set(static (SectionStyle style) => style.HatchPatternPlotWeightMillimeters, PlotWeight.ToSection(PlotWeight.Of(lines.Stroke(LineRole.Hatching).Width))),
            hatch.Match(Some: pattern => SetHatch(doc, pattern), None: static () => Step.Set(static (SectionStyle style) => style.HatchIndex, RhinoMath.UnsetIntIndex)),
        ]);
}
