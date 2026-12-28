using Rasm.Drafting;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class DimensionStyles : CurrentTable<DimensionStyle> {
    private DimensionStyles() { }

    public static DimensionStyles Table { get; } = new();

    // --- [ROWS]

    protected override RhinoDocCommonTable<DimensionStyle> Host(RhinoDoc doc) => doc.DimStyles;

    protected override DimensionStyle Fresh() => new();

    protected override DimensionStyle Copy(DimensionStyle live) => live.Duplicate();

    protected override string FreeName(RhinoDoc doc) => doc.DimStyles.GetUnusedStyleName();

    protected override int Insert(RhinoDoc doc, DimensionStyle row) => doc.DimStyles.Add(row, reference: false);

    protected override Option<Func<RhinoDoc, DimensionStyle, int>> Reference => Some<Func<RhinoDoc, DimensionStyle, int>>(static (doc, row) => doc.DimStyles.Add(row, reference: true));

    protected override bool Write(RhinoDoc doc, DimensionStyle row, int index) => doc.DimStyles.Modify(row, index, quiet: true);

    protected override int CurrentIndex(RhinoDoc doc) => doc.DimStyles.CurrentIndex;

    protected override bool Activate(RhinoDoc doc, int index) => doc.DimStyles.SetCurrent(index, quiet: true);

    protected internal override Func<DimensionStyle, bool> InUse(RhinoDoc doc) {
        HashSet<Guid> used = toHashSet((ObjectTarget.All.InSpace(ActiveSpace.None, ObjectType.Annotation | ObjectType.ClipPlane).Settings
                    .Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings)))
                + Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Bind(static definition => Conversions.Rows(definition.GetObjects())))
            .Choose(static user => user switch {
                AnnotationObjectBase annotation => Some(annotation.AnnotationGeometry.DimensionStyleId),
                ClippingPlaneObject plane => Some(plane.ClippingPlaneGeometry.DimensionStyleId),
                _ => Option<Guid>.None,
            }));
        ILookup<Guid, Guid> children = Live(doc).ToLookup(static style => style.ParentId, static style => style.Id);
        return row => used.Contains(row.Id) || row.Index == doc.DimStyles.CurrentIndex || children[row.Id].Any(child => doc.DimStyles.Find(child, ignoreDeleted: true) is not null);
    }

    // --- [CONTENT]

    protected override Seq<(Func<DimensionStyle, object?> Read, Func<DimensionStyle, Step<DimensionStyle>> Take)> Contents => [
        (static row => row.DimensionScale,
            static prior => Step.Write<DimensionStyle>(row => use(() => prior.DimensionScaleValue).Bind(scale => IO.lift(() => { row.DimensionScaleValue = scale; })).Bracket())),
        Texts(static row => row.GetUserStrings(), static row => row),
    ];

    protected override Unit Settle(RhinoDoc doc, Option<DimensionStyle> live, DimensionStyle staged, Func<Guid, Option<DimensionStyle>> rows) {
        staged.ParentId = Conversions.Unset(live.Map(static row => row.ParentId));
        return Conversions.Present(!staged.IsChild, staged).Iter(static row => row.ClearAllFieldOverrides());
    }

    // --- [EFFECTIVE]

    public static IO<System.Drawing.Bitmap> Preview(DimensionStyle style, System.Drawing.Size pixels, bool transparent = false)
        => IO.lift(() => Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels))
            .Bind(_ => Scopes.Acquired(Calls.Of(() => style.CreatePreviewBitmap(pixels.Width, pixels.Height, transparent))))
            .OnMainThread;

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

    public static RowSpec<DimensionStyle> Standard(RhinoDoc doc, StyleMetrics metrics)
        => new(Name(metrics.Size, metrics.Scale), [Step.Write<DimensionStyle>(static style => IO.lift(style.DeleteAllUserStrings)), SetLettering(doc, metrics)]);

    public static Step<DimensionStyle> SetBuiltIn(RhinoDoc doc, string name)
        => Table.CopyFrom(Scopes.Acquired(Calls.Many(() => doc.DimStyles.BuiltInStyles))
            .Bind(styles => IO.lift(styles.Find(row => Table.Names.Equals(row.Name, name)).ToFin(Fault.Of(RhinoReason.Missing, name)))));

    public static Step<DimensionStyle> ScaleLengths(double scale)
        => Step.Write<DimensionStyle>(style => IO.lift(() => Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale).Map(_ => {
            style.ScaleLengthValues(scale);
            return unit;
        })));

    public static Step<DimensionStyle> SetFieldOverride(DimensionStyle.Field field, bool overridden = true)
        => Step.Write<DimensionStyle>(style => IO.lift(() => Conversions.Known(field)
            .Bind(static known => Fault.Unless(known is not (DimensionStyle.Field.Unset or DimensionStyle.Field.Count), RhinoReason.Invalid, known).Map(_ => known))
            .Map(known => {
                Action write = overridden ? () => style.SetFieldOverride(known) : () => style.ClearFieldOverride(known);
                write();
                return unit;
            }))) with {
            Holds = Some<Func<DimensionStyle, bool>>(style => style.IsFieldOverriden(field) == overridden),
        };

    public static Step<DimensionStyle> ClearAllFieldOverrides()
        => Step.Write<DimensionStyle>(static style => IO.lift(style.ClearAllFieldOverrides)) with { Holds = Some<Func<DimensionStyle, bool>>(static style => !style.HasFieldOverrides) };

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
                 double Barbed(Terminator terminator, UnitsNet.Length length) => Page(length) * (terminator == Terminator.RightAngleArrow ? double.Sqrt(2d) : 1d);
                 DimensionMetrics dimensions = metrics.Dimensions;
                 double gap = Page(dimensions.TextGap);
                 (staged.UnitSystem, staged.DimensionScaleValue) = (doc.PageUnitSystem, scale);
                 (staged.TextHeight, staged.TextGap, staged.MaskOffset, staged.BaselineSpacing) =
                     (Page(metrics.Height), gap, gap, Page(dimensions.BaselineSpacing));
                 (staged.LineSpaceScale, staged.StackHeightScale) = ((metrics.BaselineSpacing / metrics.Height).ToDouble() / advance, (metrics.LowercaseHeight / metrics.Height).ToDouble());
                 (staged.ArrowType1, staged.ArrowType2, staged.LeaderArrowType) = (Arrow(dimensions.Start), Arrow(dimensions.End), Arrow(dimensions.Leader));
                 (staged.ArrowLength, staged.LeaderArrowLength, staged.ClippingArrowLength) =
                     (Barbed(dimensions.Start, dimensions.ArrowLength), Barbed(dimensions.Leader, dimensions.LeaderArrowLength), Page(dimensions.ArrowLength));
                 (staged.ExtensionLineOffset, staged.ExtensionLineExtension, staged.LeaderLandingLength) =
                     (Page(dimensions.ExtensionOffset), Page(dimensions.ExtensionOverrun), Page(dimensions.LeaderLanding));
                 (staged.DimTextLocation, staged.DimTextAngleType) = metrics.Convention.Dimensions.Reading switch {
                     ReadingDirection.Aligned => (DimensionStyle.TextLocation.AboveDimLine, DimensionStyle.LeaderContentAngleStyle.Aligned),
                     ReadingDirection.Unidirectional => (DimensionStyle.TextLocation.InDimLine, DimensionStyle.LeaderContentAngleStyle.Horizontal),
                 };
                 (staged.LengthResolution, staged.AlternateLengthResolution) = (
                     resolution.Precision(staged.DimensionLengthDisplay, LengthUnit.FromKnownUnitSystem(staged.DimensionLengthDisplayUnit(doc.RuntimeSerialNumber))),
                     resolution.Precision(staged.AlternateDimensionLengthDisplay, LengthUnit.FromKnownUnitSystem(staged.AlternateDimensionLengthDisplayUnit(doc.RuntimeSerialNumber))));
             })
             select written).Bracket());

    private static DimensionStyle.ArrowType Arrow(Terminator terminator)
        => terminator.Map(closedArrow: DimensionStyle.ArrowType.SolidTriangle, hollowArrow: DimensionStyle.ArrowType.SolidTriangle,
            openArrow: DimensionStyle.ArrowType.SolidTriangle, rightAngleArrow: DimensionStyle.ArrowType.OpenArrow, oblique: DimensionStyle.ArrowType.Tick,
            dot: DimensionStyle.ArrowType.Dot, origin: DimensionStyle.ArrowType.Dot, slenderArrow: DimensionStyle.ArrowType.LongTriangle);

    private static IO<double> Advance(DimensionStyle staged)
        => Annotations.Metrics(staged.Font).Bind(static metrics => {
            double advance = metrics.LineSpace * metrics.GlyphScale;
            return IO.lift(Fault.Unless(advance is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, advance).Map(_ => advance));
        });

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

    public static IO<Unit> ModifyAnnotation(RhinoDoc doc, DimensionStyle style, AnnotationBase annotation)
        => Commits.Write(doc,
            from parent in Parent(doc, annotation)
            let index = parent.Index
            from modified in EditTransaction.Recorded(
                Scopes.Acquired(IO.lift(() => Table.Copy(parent))),
                Calls.Accepted(() => doc.DimStyles.Modify(style, annotation) is not ModifyType.NotSaved),
                (prior, _) => Calls.Accepted(() => Table.Write(doc, prior, index)))
            select modified);

    public static IO<Unit> Saved(RhinoDoc doc, AnnotationBase annotation)
        => IO.lift(() => annotation.HasPropertyOverrides).Bind(overridden => when(overridden,
            Commits.Write(doc,
                from parent in Parent(doc, annotation)
                from saved in Table.Put(doc, parent.Id, [Table.CopyFrom(Effective(doc, annotation, Some(parent)))])
                from cleared in Calls.Accepted(annotation.ClearPropertyOverrides)
                select cleared)).As()).OnMainThread;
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
