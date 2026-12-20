using Rasm.Drafting.Sheets;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Scales;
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

    // --- [HIERARCHY]

    public static IO<DimensionStyle> FindRoot(RhinoDoc doc, ComponentRef<DimensionStyle> address, bool ignoreDeleted = true)
        => Table.Find(doc, address)
            .Bind(row => Calls.Of(() => doc.DimStyles.FindRoot(row.Id, ignoreDeleted)))
            .OnMainThread;

    public static bool IsChildOf(DimensionStyle style, Guid parentId) => style.IsChildOf(parentId);

    public static IO<DimensionStyle> Duplicate(
        RhinoDoc doc, ComponentRef<DimensionStyle> source, string newName, Option<ComponentRef<DimensionStyle>> parent = default, Seq<Step<DimensionStyle>> edits = default)
        => Commits.Commit(doc, nameof(Duplicate),
            from valid in IO.lift(() => Fault.Unless(ModelComponent.IsValidComponentName(newName), RhinoReason.Unqualified, newName))
            from template in Table.Find(doc, source)
            from parentRow in parent.Traverse(address => Table.Find(doc, address)).As()
            let parentId = parentRow.Map(static row => row.Id).IfNone(Guid.Empty)
            from cloned in (from copy in use(() => template.Duplicate(newName, Guid.NewGuid(), parentId))
                            from staged in Scopes.Retained(copy, EditStage.InPlace<DimensionStyle>().Apply(copy, edits))
                            from index in IO.lift(() => Conversions.Present(doc.DimStyles.Add(staged, reference: false)).ToFin(Fault.Of(RhinoReason.Declined, newName)))
                            from added in Table.Find(doc, new ComponentRef<DimensionStyle>.ByIndex(index))
                            select added).Bracket()
            select cloned,
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<System.Drawing.Bitmap> Preview(DimensionStyle style, System.Drawing.Size pixels, bool transparent = false)
        => IO.lift(() => Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels))
            .Bind(_ => Scopes.Acquired(Calls.Of(() => style.CreatePreviewBitmap(pixels.Width, pixels.Height, transparent))))
            .OnMainThread;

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

    public static Step<DimensionStyle> ScaleLengths(double scale)
        => Step.Write<DimensionStyle>(style => IO.lift(() => Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale).Map(_ => {
            style.ScaleLengthValues(scale);
            return unit;
        })));

    public static Step<DimensionStyle> SetFieldOverride(DimensionStyle.Field field)
        => Step.Write<DimensionStyle>(style => IO.lift(() => ValidField(field).Map(valid => {
            style.SetFieldOverride(valid);
            return unit;
        }))) with { Holds = Some<Func<DimensionStyle, bool>>(style => style.IsFieldOverriden(field)) };

    public static Step<DimensionStyle> ClearFieldOverride(DimensionStyle.Field field)
        => Step.Write<DimensionStyle>(style => IO.lift(() => ValidField(field).Map(valid => {
            style.ClearFieldOverride(valid);
            return unit;
        }))) with { Holds = Some<Func<DimensionStyle, bool>>(style => !style.IsFieldOverriden(field)) };

    public static Step<DimensionStyle> ClearAllFieldOverrides()
        => Step.Write<DimensionStyle>(static style => IO.lift(style.ClearAllFieldOverrides)) with { Holds = Some<Func<DimensionStyle, bool>>(static style => !style.HasFieldOverrides) };

    public static Step<DimensionStyle> SetUseKerning(bool useKerning)
        => Step.Set<DimensionStyle, bool>(static style => style.UseKerning, static (style, value) => style.UseKerning = value, useKerning);

    public static Step<DimensionStyle> SetLineSpaceScale(double scale)
        => Step.Write<DimensionStyle>(style => IO.lift(() => Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale).Map(_ => {
            style.LineSpaceScale = scale;
            return unit;
        }))) with { Holds = Some<Func<DimensionStyle, bool>>(style => style.LineSpaceScale == scale) };

    public static Step<DimensionStyle> SetClippingArrows(DimensionStyle.ClippingArrowType first, DimensionStyle.ClippingArrowType second, double length)
        => Step.Write<DimensionStyle>(style => IO.lift(() =>
            (Conversions.Known(first), Conversions.Known(second), Fault.Unless(length is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, length))
                .Apply((arrow1, arrow2, _) => {
                    (style.ClippingArrowType1, style.ClippingArrowType2, style.ClippingArrowLength) = (arrow1, arrow2, length);
                    return unit;
                }).As())) with {
            Holds = Some<Func<DimensionStyle, bool>>(style => (style.ClippingArrowType1, style.ClippingArrowType2, style.ClippingArrowLength) == (first, second, length)),
        };

    public static Step<DimensionStyle> SetScaleBarLengths(double leftMillimeters, double rightMillimeters)
        => Step.Write<DimensionStyle>(style => IO.lift(() =>
            (Fault.Unless(leftMillimeters is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, leftMillimeters),
             Fault.Unless(rightMillimeters is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, rightMillimeters))
                .Apply((_, _) => {
                    (style.ScaleLeftLengthMillimeters, style.ScaleRightLengthMillimeters) = (leftMillimeters, rightMillimeters);
                    return unit;
                }).As())) with {
            Holds = Some<Func<DimensionStyle, bool>>(style => (style.ScaleLeftLengthMillimeters, style.ScaleRightLengthMillimeters) == (leftMillimeters, rightMillimeters)),
        };

    public static Step<DimensionStyle> SetSuppressDimensionLines(bool first, bool second)
        => Step.Write<DimensionStyle>(style => IO.lift(() => {
            (style.SuppressDimensionLine1, style.SuppressDimensionLine2) = (first, second);
        })) with { Holds = Some<Func<DimensionStyle, bool>>(style => (style.SuppressDimensionLine1, style.SuppressDimensionLine2) == (first, second)) };

    public static Step<DimensionStyle> SetFit(DimensionStyle.ArrowFit arrowFit, DimensionStyle.TextFit textFit, bool forceLineBetweenExtensions)
        => Step.Write<DimensionStyle>(style => IO.lift(() =>
            (Conversions.Known(arrowFit), Conversions.Known(textFit))
                .Apply((arrow, text) => {
                    (style.FitArrow, style.FitText, style.ForceDimensionLineBetweenExtensionLines) = (arrow, text, forceLineBetweenExtensions);
                    return unit;
                }).As())) with {
            Holds = Some<Func<DimensionStyle, bool>>(style => (style.FitArrow, style.FitText, style.ForceDimensionLineBetweenExtensionLines) == (arrowFit, textFit, forceLineBetweenExtensions)),
        };

    private static Fin<DimensionStyle.Field> ValidField(DimensionStyle.Field field)
        => Conversions.Known(field).Bind(static known => Fault.Unless(known is not (DimensionStyle.Field.Unset or DimensionStyle.Field.Count), RhinoReason.Invalid, known).Map(_ => known));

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
        => Fonts.Metrics(staged.Font).Bind(static metrics => {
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
        => Commits.Commit(doc, nameof(ModifyAnnotation), Calls.Accepted(() => doc.DimStyles.Modify(style, annotation) is not ModifyType.NotSaved), new Redraw.Silent())
            .Map(static _ => unit).OnMainThread;

    public static IO<Unit> Saved(RhinoDoc doc, AnnotationBase annotation)
        => IO.lift(() => annotation.HasPropertyOverrides).Bind(overridden => when(overridden,
            Commits.Commit(doc, nameof(Saved),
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
                 select cleared).Bracket(),
                new Redraw.Silent()).Map(static _ => unit)).As()).OnMainThread;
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
