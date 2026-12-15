using QuikGraph;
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

    protected override Func<DimensionStyle, bool> InUse(RhinoDoc doc)
        => map(toHashSet(ObjectTarget.All.Every(ObjectType.Annotation | ObjectType.ClipPlane).Settings
                .Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings)))
                .Choose(static user => user switch {
                    AnnotationObjectBase annotation => Some(annotation.AnnotationGeometry.DimensionStyleId),
                    ClippingPlaneObject plane => Some(plane.ClippingPlaneGeometry.DimensionStyleId),
                    _ => Option<Guid>.None,
                })), used =>
            map(Live(doc).ToLookup(static style => style.ParentId, static style => style.Id), children =>
                (DimensionStyle row) => used.Contains(row.Id) || row.Index == doc.DimStyles.CurrentIndex || children[row.Id].Any(child => doc.DimStyles.Find(child, ignoreDeleted: true) is not null)));

    // --- [SOURCES]

    internal static IO<Seq<RowSpec<DimensionStyle>>> Ordered(RhinoDoc doc, Seq<DimensionStyleSpec> specs)
        => from declared in IO.lift(() => specs.ToLookup(static spec => spec.Name, ComponentRef<DimensionStyle>.Names))
           from edges in specs.MapM(spec => Source(doc, declared, spec))
           let dependents = edges.Somes().ToLookup(static edge => edge.Source)
           from order in IO.lift(specs.ToBidirectionalGraph(spec => dependents[spec], allowParallelEdges: false).SourceFirst(static cycle => Fault.Of(RhinoReason.Repeated, cycle)))
           select order.Map(spec => new RowSpec<DimensionStyle>(spec.Name, spec.Source.Map(source => Copied(source.Find(doc.DimStyles))).ToSeq() + spec.Edits)).Strict();

    private static IO<Option<SEquatableEdge<DimensionStyleSpec>>> Source(RhinoDoc doc, ILookup<string, DimensionStyleSpec> declared, DimensionStyleSpec dependent)
        => from name in dependent.Source.Traverse(source => source switch {
            ComponentRef<DimensionStyle>.ByName { Name: var named } => IO.pure(named),
            ComponentRef<DimensionStyle>.ById or ComponentRef<DimensionStyle>.ByIndex => source.Find(doc.DimStyles).Map(static row => row.Name),
        }).As()
           select from held in name
                  from dependency in toSeq(declared[held]).Find(spec => spec != dependent)
                  select new SEquatableEdge<DimensionStyleSpec>(dependency, dependent);

    private static Step<DimensionStyle> Copied(IO<DimensionStyle> source)
        => Step.Write<DimensionStyle>(style => source.Bind(found => IO.lift(() => style.CopyFrom(found))).Bracket());

    // --- [EFFECTIVE]

    internal static IO<DimensionStyle> Parent(RhinoDoc doc, AnnotationBase annotation)
        => IO.lift(() => Conversions.Required(doc.DimStyles.Find(annotation.DimensionStyleId, ignoreDeleted: false)));

    public static IO<DimensionStyle> Effective(RhinoDoc doc, AnnotationBase annotation, Option<DimensionStyle> parent)
        => parent.Match(Some: static style => IO.pure(style), None: () => Parent(doc, annotation)).Bind(held => use(IO.lift(() => Conversions.Required(annotation.GetDimensionStyle(held)))));

    // --- [AUTHORING]

    public static string Name(SheetSize size, DrawingScale scale) => $"{size.Name} {scale}";

    public static DimensionStyleSpec Standard(RhinoDoc doc, StyleMetrics metrics)
        => new(Name(metrics.Size, metrics.Scale), [Step.Write<DimensionStyle>(static style => IO.lift(style.DeleteAllUserStrings)), SetLettering(doc, metrics)]);

    public static Step<DimensionStyle> SetFont(Font font)
        => Step.Write<DimensionStyle>(style => IO.lift(() => { style.Font = font; })) with { Holds = Some<Func<DimensionStyle, bool>>(style => SameFont(style.Font, font)) };

    public static Step<DimensionStyle> SetBuiltIn(RhinoDoc doc, string name)
        => Copied(Products.Acquired(Products.Many(() => doc.DimStyles.BuiltInStyles))
            .Bind(styles => IO.lift(styles.Find(row => ComponentRef<DimensionStyle>.Names.Equals(row.Name, name)).ToFin(Fault.Of(RhinoReason.Missing, name)))));

    public static Step<DimensionStyle> SetLettering(RhinoDoc doc, StyleMetrics metrics)
        => Step.Write<DimensionStyle>(staged =>
            (from advance in Advance(staged)
             from resolution in IO.lift(Resolution.Validated(metrics.Resolution))
             let modelPerPage = Quantities.As(metrics.Scale.ToModel(Quantities.From(1d, doc.PageUnits)), doc.ModelUnits)
             from paper in use(() => LengthValue.Create(1d, doc.ModelUnits, LengthValue.StringFormat.CleanProperFraction))
             from model in use(() => LengthValue.Create(modelPerPage, doc.ModelUnits, LengthValue.StringFormat.CleanProperFraction))
             from scale in use(() => ScaleValue.Create(paper, model, ScaleValue.ScaleStringFormat.RatioFormat))
             from written in IO.lift(() => {
                 double Page(UnitsNet.Length length) => Quantities.As(length, doc.PageUnits);
                 (DimensionStyle.ArrowType arrow, double arrowLength) = (
                     metrics.Convention.Terminator.Map(closedArrow: DimensionStyle.ArrowType.SolidTriangle, openArrow: DimensionStyle.ArrowType.OpenArrow, oblique: DimensionStyle.ArrowType.Tick, dot: DimensionStyle.ArrowType.Dot),
                     Page(metrics.TerminatorLength));
                 (staged.UnitSystem, staged.DimensionScaleValue) = (doc.PageUnitSystem, scale);
                 (staged.TextHeight, staged.TextGap, staged.MaskOffset, staged.BaselineSpacing) =
                     (Page(metrics.Height), Page(metrics.CharacterSpacing), Page(metrics.CharacterSpacing), Page(metrics.DimensionLineSpacing));
                 (staged.LineSpaceScale, staged.StackHeightScale) = ((metrics.BaselineSpacing / metrics.Height).ToDouble() / advance, (metrics.LowercaseHeight / metrics.Height).ToDouble());
                 (staged.ArrowType1, staged.ArrowType2, staged.ArrowLength, staged.LeaderArrowLength, staged.ClippingArrowLength) = (arrow, arrow, arrowLength, arrowLength, arrowLength);
                 (staged.ExtensionLineOffset, staged.ExtensionLineExtension, staged.LeaderLandingLength) =
                     (Page(metrics.ExtensionGap), Page(metrics.ExtensionOvershoot), Page(metrics.ReferenceLineLength));
                 (staged.LengthResolution, staged.AlternateLengthResolution) = (
                     resolution.Precision(staged.DimensionLengthDisplay, LengthUnit.FromKnownUnitSystem(staged.DimensionLengthDisplayUnit(doc.RuntimeSerialNumber))),
                     resolution.Precision(staged.AlternateDimensionLengthDisplay, LengthUnit.FromKnownUnitSystem(staged.AlternateDimensionLengthDisplayUnit(doc.RuntimeSerialNumber))));
             })
             select written).Bracket());

    private static IO<double> Advance(DimensionStyle staged)
        => (from probe in use(() => staged.Duplicate())
            from sized in IO.lift(() => { (probe.TextHeight, probe.LineSpaceScale, probe.DimensionScale) = (1d, 1d, 1d); })
            from lines in use(Products.Of(() => TextEntity.Create("H\nH", Plane.WorldXY, probe, wrapped: false, rectWidth: 0d, rotationRadians: 0d)))
            select lines.GetBoundingBox(accurate: true).Diagonal.Y - probe.TextHeight).Bracket();

    private static bool SameFont(Font left, Font right)
        => (left.PostScriptName, left.RichTextFontName, left.Weight, left.Style, left.Stretch, left.Underlined, left.Strikeout, left.PointSize)
            == (right.PostScriptName, right.RichTextFontName, right.Weight, right.Style, right.Stretch, right.Underlined, right.Strikeout, right.PointSize);

    // --- [OVERRIDES]

    public static IO<Unit> Override(RhinoDoc doc, AnnotationBase annotation, Seq<Step<DimensionStyle>> steps)
        => (from effective in Effective(doc, annotation, None)
            from edited in EditStage.InPlace<DimensionStyle>().Apply(effective, steps)
            from candidate in use(() => edited.Duplicate())
            from assigned in Products.Accepted(() => {
                candidate.ClearName();
                candidate.ClearId();
                candidate.ClearIndex();
                candidate.ParentId = annotation.DimensionStyleId;
                return annotation.SetOverrideDimStyle(candidate);
            })
            select assigned).Bracket();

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
             from saved in Products.Accepted(() => doc.DimStyles.Modify(staged, parent.Index, quiet: true))
             from cleared in Products.Accepted(annotation.ClearPropertyOverrides)
             select cleared).Bracket()).As());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DimensionFields {
    internal static Seq<DimensionStyle.Field> All { get; } =
        toSeq(Enum.GetValues<DimensionStyle.Field>()).Filter(static field => field is not (DimensionStyle.Field.Unset or DimensionStyle.Field.Count)).Strict();

    extension(DimensionStyle style) {
        public Seq<DimensionStyle.Field> Overridden => All.Filter(style.IsFieldOverriden).Strict();
    }

    extension(AnnotationBase annotation) {
        public Seq<DimensionStyle.Field> Overridden => All.Filter(annotation.IsPropertyOverridden).Strict();
    }
}
