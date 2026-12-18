using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DimensionStyleSpec(string Name, Seq<Step<DimensionStyle>> Edits) {
    public Option<ComponentRef<DimensionStyle>> Source { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DimensionStyles : CurrentTable<DimensionStyle> {

    // --- [ROWS]

    private DimensionStyles() { }

    public static DimensionStyles Table { get; } = new();

    protected override RhinoDocCommonTable<DimensionStyle> Host(RhinoDoc doc) => doc.DimStyles;

    protected override DimensionStyle Fresh() => new();

    protected override DimensionStyle Copy(DimensionStyle live) => live.Duplicate();

    protected override string FreeName(RhinoDoc doc) => doc.DimStyles.GetUnusedStyleName();

    protected override int Insert(RhinoDoc doc, DimensionStyle row) => doc.DimStyles.Add(row, reference: false);

    protected override Option<Func<RhinoDoc, DimensionStyle, int>> Reference => Some<Func<RhinoDoc, DimensionStyle, int>>(static (doc, row) => doc.DimStyles.Add(row, reference: true));

    protected override bool Write(RhinoDoc doc, DimensionStyle row, int index) => doc.DimStyles.Modify(row, index, quiet: true);

    protected override int CurrentIndex(RhinoDoc doc) => doc.DimStyles.CurrentIndex;

    protected override bool Activate(RhinoDoc doc, int index) => doc.DimStyles.SetCurrent(index, quiet: true);

    protected override Option<Guid> Parent(DimensionStyle row) => Conversions.Present(row.ParentId);

    protected override Option<Func<RhinoDoc, int>> Unused => Some<Func<RhinoDoc, int>>(static doc => doc.DimStyles.PurgeUnused());

    protected override Func<DimensionStyle, bool> InUse(RhinoDoc doc) {
        HashSet<Guid> used = toHashSet(ObjectTarget.All.Every(ObjectType.Annotation | ObjectType.ClipPlane).Settings
            .Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings)))
            .Choose(static user => user switch {
                AnnotationObjectBase annotation => Some(annotation.AnnotationGeometry.DimensionStyleId),
                ClippingPlaneObject plane => Some(plane.ClippingPlaneGeometry.DimensionStyleId),
                _ => Option<Guid>.None,
            }));
        ILookup<Guid, Guid> children = Live(doc).ToLookup(static style => style.ParentId, static style => style.Id);
        return row => used.Contains(row.Id) || row.Index == doc.DimStyles.CurrentIndex || children[row.Id].Any(child => doc.DimStyles.Find(child, ignoreDeleted: true) is not null);
    }

    // --- [SOURCES]

    internal static IO<Seq<RowSpec<DimensionStyle>>> Ordered(RhinoDoc doc, Seq<DimensionStyleSpec> specs)
        => (from unique in IO.lift(() => Conversions.Unique(specs, static spec => spec.Name, Table.Names))
            let declared = unique.Map(static spec => spec.Name).ToHashSet(Table.Names)
            from rows in unique.MapM(spec => spec.Source.Traverse(source => source switch {
                ComponentRef<DimensionStyle>.ByName name when declared.Contains(name.Name) => IO.pure(name.Name),
                ComponentRef<DimensionStyle>.ByName or ComponentRef<DimensionStyle>.ById or ComponentRef<DimensionStyle>.ByIndex =>
                    Table.Find(doc, source).Map(static row => row.Name),
            }).As().Map(name => (Spec: spec, Sources: name.ToSeq())))
            from order in IO.lift(RowPlan.Ordered(rows, static row => row.Spec.Name, static row => row.Sources, Table.Names))
            select order.Map(row => new RowSpec<DimensionStyle>(row.Spec.Name,
                row.Spec.Source.Map(source => Copied(Table.Find(doc, source))).ToSeq() + row.Spec.Edits)).Strict()).OnMainThread;

    private static Step<DimensionStyle> Copied(IO<DimensionStyle> source) => Step.Write<DimensionStyle>(style => source.Bind(found => IO.lift(() => style.CopyFrom(found))).Bracket());

    // --- [EFFECTIVE]

    internal static IO<DimensionStyle> Parent(RhinoDoc doc, AnnotationBase annotation)
        => IO.lift(() => {
            Guid id = annotation.DimensionStyleId;
            return Conversions.Required(doc.DimStyles.Find(id, ignoreDeleted: false), subject: id);
        }).OnMainThread;

    public static IO<DimensionStyle> Effective(RhinoDoc doc, AnnotationBase annotation, Option<DimensionStyle> parent)
        => parent.Match(Some: static style => IO.pure(style), None: () => Parent(doc, annotation))
            .Bind(held => use(IO.lift(() => Conversions.Required(annotation.GetDimensionStyle(held))))).OnMainThread;

    // --- [AUTHORING]

    public static string Name(SheetSize size, DrawingScale scale) => $"{size.Name} {scale}";

    public static DimensionStyleSpec Standard(RhinoDoc doc, StyleMetrics metrics)
        => new(Name(metrics.Size, metrics.Scale), [Step.Write<DimensionStyle>(static style => IO.lift(style.DeleteAllUserStrings)), SetLettering(doc, metrics)]);

    public static Step<DimensionStyle> SetFont(Font font) {
        static (string, string, string, Font.FontWeight, Font.FontStyle, Font.FontStretch, bool, bool, double) Face(Font face)
            => (face.FamilyName, face.PostScriptName, face.RichTextFontName, face.Weight, face.Style, face.Stretch, face.Underlined, face.Strikeout, face.PointSize);
        return Step.Write<DimensionStyle>(style => IO.lift(() => { style.Font = font; })) with {
            Holds = Some<Func<DimensionStyle, bool>>(style => Face(style.Font) == Face(font)),
        };
    }

    public static Step<DimensionStyle> SetBuiltIn(RhinoDoc doc, string name)
        => Copied(Scopes.Acquired(Calls.Many(() => doc.DimStyles.BuiltInStyles))
            .Bind(styles => IO.lift(styles.Find(row => Table.Names.Equals(row.Name, name)).ToFin(Fault.Of(RhinoReason.Missing, name)))));

    public static Step<DimensionStyle> SetLettering(RhinoDoc doc, StyleMetrics metrics)
        => Step.Write<DimensionStyle>(staged =>
            (from advance in Advance(staged)
             from resolution in IO.lift(Resolution.Validated(metrics.Resolution))
             let units = (Page: doc.PageUnits, Model: doc.ModelUnits)
             let modelPerPage = Quantities.As(metrics.Scale.ToModel(Quantities.From(1d, units.Page)), units.Model)
             from representable in IO.lift(Fault.Unless(modelPerPage is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, metrics.Scale))
             from paper in use(Calls.Of(() => LengthValue.Create(1d, units.Page, LengthValue.StringFormat.CleanProperFraction)))
             from model in use(Calls.Of(() => LengthValue.Create(modelPerPage, units.Model, LengthValue.StringFormat.CleanProperFraction)))
             from scale in use(Calls.Of(() => ScaleValue.Create(paper, model, ScaleValue.ScaleStringFormat.RatioFormat)))
             from written in IO.lift(() => {
                 double Page(UnitsNet.Length length) => Quantities.As(length, units.Page);
                 DimensionMetrics dimensions = metrics.Dimensions;
                 double gap = Page(dimensions.TextGap);
                 (staged.UnitSystem, staged.DimensionScaleValue) = (doc.PageUnitSystem, scale);
                 (staged.TextHeight, staged.TextGap, staged.MaskOffset, staged.BaselineSpacing) =
                     (Page(metrics.Height), gap, gap, Page(dimensions.BaselineSpacing));
                 (staged.LineSpaceScale, staged.StackHeightScale) = ((metrics.BaselineSpacing / metrics.Height).ToDouble() / advance, (metrics.LowercaseHeight / metrics.Height).ToDouble());
                 (staged.ArrowType1, staged.ArrowType2, staged.LeaderArrowType) = (Arrow(dimensions.Start), Arrow(dimensions.End), Arrow(dimensions.Leader));
                 (staged.ArrowLength, staged.LeaderArrowLength, staged.ClippingArrowLength) =
                     (Page(dimensions.ArrowLength), Page(dimensions.LeaderArrowLength), Page(dimensions.ArrowLength));
                 (staged.ExtensionLineOffset, staged.ExtensionLineExtension, staged.LeaderLandingLength) =
                     (Page(dimensions.ExtensionOffset), Page(dimensions.ExtensionOverrun), Page(dimensions.LeaderLanding));
                 (staged.LengthResolution, staged.AlternateLengthResolution) = (
                     resolution.Precision(staged.DimensionLengthDisplay, LengthUnit.FromKnownUnitSystem(staged.DimensionLengthDisplayUnit(doc.RuntimeSerialNumber))),
                     resolution.Precision(staged.AlternateDimensionLengthDisplay, LengthUnit.FromKnownUnitSystem(staged.AlternateDimensionLengthDisplayUnit(doc.RuntimeSerialNumber))));
             })
             select written).Bracket());

    private static DimensionStyle.ArrowType Arrow(Terminator terminator)
        => terminator.Map(closedArrow: DimensionStyle.ArrowType.SolidTriangle, openArrow: DimensionStyle.ArrowType.OpenArrow,
            oblique: DimensionStyle.ArrowType.Tick, dot: DimensionStyle.ArrowType.Dot);

    private static IO<double> Advance(DimensionStyle staged)
        => (from probe in use(() => staged.Duplicate())
            from sized in IO.lift(() => { (probe.TextHeight, probe.LineSpaceScale, probe.DimensionScale) = (1d, 1d, 1d); })
            from lines in use(Calls.Of(() => TextEntity.Create("H\nH", Plane.WorldXY, probe, wrapped: false, rectWidth: 0d, rotationRadians: 0d)))
            let advance = lines.GetBoundingBox(accurate: true).Diagonal.Y - probe.TextHeight
            from valid in IO.lift(Fault.Unless(advance is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, advance))
            select advance).Bracket();

    // --- [OVERRIDES]

    public static IO<Unit> Override(RhinoDoc doc, AnnotationBase annotation, Seq<Step<DimensionStyle>> steps)
        => (from effective in Effective(doc, annotation, None)
            from candidate in Scopes.Retained(effective, EditStage.InPlace<DimensionStyle>().Apply(effective, steps))
            from assigned in Calls.Accepted(() => {
                candidate.ClearName();
                candidate.ClearId();
                candidate.ClearIndex();
                candidate.ParentId = annotation.DimensionStyleId;
                return annotation.SetOverrideDimStyle(candidate);
            })
            select assigned).Bracket().OnMainThread;

    public static IO<Unit> Saved(RhinoDoc doc, AnnotationBase annotation)
        => IO.lift(() => annotation.HasPropertyOverrides).Bind(overridden => when(overridden,
            (from parent in Parent(doc, annotation)
             from rooted in IO.lift(Fault.Unless(!parent.IsChild, RhinoReason.Unsupported, (parent.Name, parent.ParentId)))
             from effective in Effective(doc, annotation, Some(parent))
             from staged in use(() => parent.Duplicate())
             from copied in IO.lift(() => {
                 staged.CopyFrom(effective);
                 staged.ParentId = parent.ParentId;
             })
             from saved in Calls.Accepted(() => doc.DimStyles.Modify(staged, parent.Index, quiet: true))
             from cleared in Calls.Accepted(annotation.ClearPropertyOverrides)
             select cleared).Bracket()).As()).OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DimensionFields {
    private static Seq<DimensionStyle.Field> All { get; } =
        toSeq(Enum.GetValues<DimensionStyle.Field>()).Filter(static field => field is not (DimensionStyle.Field.Unset or DimensionStyle.Field.Count)).Strict();

    extension(DimensionStyle style) {
        public Seq<DimensionStyle.Field> Overridden => All.Filter(style.IsFieldOverriden).Strict();
    }

    extension(AnnotationBase annotation) {
        public Seq<DimensionStyle.Field> Overridden => All.Filter(annotation.IsPropertyOverridden).Strict();
    }
}
