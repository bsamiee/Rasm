using System.Runtime.CompilerServices;
using QuikGraph;
using Rasm.Drafting;
using Rasm.Rhino.Blocks;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Persistence;
using Rhino;
using Rhino.DocObjects;
using DistanceDisplayMode = Rhino.UI.DistanceDisplayMode;

namespace Rasm.Rhino.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DimensionStyleSpec(string Name, Seq<RowEdit<DimensionStyle>> Edits) {
    public Option<ComponentRef<DimensionStyle>> Source { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DimensionStyles {

    // --- [ROWS]

    public static TableKind<DimensionStyle> Kind { get; } = new(
        static doc => doc.DimStyles,
        static () => new DimensionStyle(),
        static live => live.Duplicate(),
        static (doc, row) => doc.DimStyles.Add(row, reference: false),
        static (doc, row, index) => doc.DimStyles.Modify(row, index, quiet: true),
        static doc => doc.DimStyles.GetUnusedStyleName()) {
        Parent = static row => Conversions.Present(row.ParentId),
        InUse = InUse,
        Unchanged = Some<Func<DimensionStyle, DimensionStyle, bool>>(static (live, staged) => SameFont(live.Font, staged.Font) && StyleTables.Same(live, staged, static style => (
            style.ParentId, style.DecimalSeparator, style.FitText, style.FitArrow, UserStrings.Of(style.GetUserStrings()),
            s_fields.Map(field => (
                style.IsChild && style.IsFieldOverriden(field), GetDouble(style, field), GetInt(style, field), GetBool(style, field), GetString(style, field), GetGuid(style, field), GetColor(style, field).ToArgb()))
            .Strict()))),
    };

    private static Func<DimensionStyle, bool> InUse(RhinoDoc doc) =>
        toHashSet(Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            ObjectTypeFilter = ObjectType.Annotation | ObjectType.ClipPlane, HiddenObjects = true, ReferenceObjects = true, IdefObjects = true,
        })).Choose(static user => user switch {
            AnnotationObjectBase annotation => Some(annotation.AnnotationGeometry.DimensionStyleId),
            ClippingPlaneObject plane => Some(plane.ClippingPlaneGeometry.DimensionStyleId),
            _ => Option<Guid>.None,
        })) switch {
            var used => row => used.Contains(row.Id) || row.Index == doc.DimStyles.CurrentIndex || Kind.Live(doc).Exists(child => child.ParentId == row.Id),
        };

    internal static IO<Seq<RowSpec<DimensionStyle>>> Ordered(RhinoDoc doc, Seq<DimensionStyleSpec> specs) =>
        from edges in specs.TraverseM(spec => Source(doc, specs, spec)).As()
        let dependents = edges.Somes().ToLookup(static edge => edge.Source)
        from order in IO.lift(specs.ToBidirectionalGraph(spec => dependents[spec], allowParallelEdges: false).Condensed.SourceFirst)
        select order.Map(spec => new RowSpec<DimensionStyle>(spec.Name, spec.Source.Map(source => Copied(Rows.Find(doc.DimStyles, source))).ToSeq() + spec.Edits))
            .Strict();

    private static IO<Option<SEquatableEdge<DimensionStyleSpec>>> Source(RhinoDoc doc, Seq<DimensionStyleSpec> specs, DimensionStyleSpec dependent) =>
        from name in dependent.Source.Traverse(source => source is ComponentRef<DimensionStyle>.ByName named ? IO.pure(named.Name) : Rows.Find(doc.DimStyles, source).Map(static row => row.Name)).As()
        select from held in name
               from dependency in specs.Find(spec => spec != dependent && Kind.Names.Equals(spec.Name, held))
               select new SEquatableEdge<DimensionStyleSpec>(dependency, dependent);

    private static RowEdit<DimensionStyle> Copied(IO<DimensionStyle> source) =>
        Rows.Write<DimensionStyle>(style =>
            (from found in source
             from copied in IO.lift(() => style.CopyFrom(found))
             select copied).Bracket());

    // --- [FIELDS]

    private static readonly Seq<DimensionStyle.Field> s_fields =
        toSeq(Enum.GetValues<DimensionStyle.Field>()).Filter(static field => field is not (DimensionStyle.Field.Unset or DimensionStyle.Field.Count)).Strict();

    extension(DimensionStyle style) {
        public Seq<DimensionStyle.Field> Overridden => s_fields.Filter(style.IsFieldOverriden).Strict();
    }

    extension(AnnotationBase annotation) {
        public Seq<DimensionStyle.Field> Overridden => s_fields.Filter(annotation.IsPropertyOverridden).Strict();
    }

    private static bool SameFont(Font left, Font right) =>
        StyleTables.Same(left, right, static font => (font.PostScriptName, font.RichTextFontName, font.Weight, font.Style, font.Stretch, font.Underlined, font.Strikeout, font.PointSize));

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern double GetDouble(DimensionStyle style, DimensionStyle.Field field);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern int GetInt(DimensionStyle style, DimensionStyle.Field field);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern bool GetBool(DimensionStyle style, DimensionStyle.Field field);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern string GetString(DimensionStyle style, DimensionStyle.Field field);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern System.Drawing.Color GetColor(DimensionStyle style, DimensionStyle.Field field);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern Guid GetGuid(DimensionStyle style, DimensionStyle.Field field);

    // --- [EFFECTIVE]

    internal static IO<DimensionStyle> Parent(RhinoDoc doc, AnnotationBase annotation) =>
        IO.lift(() => Conversions.Required(doc.DimStyles.Find(annotation.DimensionStyleId, ignoreDeleted: false)));

    public static IO<DimensionStyle> Effective(RhinoDoc doc, AnnotationBase annotation, Option<DimensionStyle> parent) =>
        from held in parent.Match(Some: static style => IO.pure(style), None: () => Parent(doc, annotation))
        from effective in use(Products.Of(() => annotation.GetDimensionStyle(held)))
        select effective;

    // --- [AUTHORING]

    public static string Name(SheetSize size, DrawingScale scale) => $"{size.Name} {scale}";

    public static DimensionStyleSpec Standard(RhinoDoc doc, StyleMetrics metrics) =>
        new(Name(metrics.Size, metrics.Scale), [Rows.Write<DimensionStyle>(static style => IO.lift(style.DeleteAllUserStrings)), SetLettering(doc, metrics)]);

    public static RowEdit<DimensionStyle> SetFont(Font font) =>
        Rows.Write<DimensionStyle>(style => IO.lift(() => SameFont(style.Font, font)).Bind(same => unless(same, IO.lift(() => { style.Font = font; })).As()));

    public static RowEdit<DimensionStyle> SetBuiltIn(RhinoDoc doc, string name) =>
        Copied(
            from styles in Products.Acquired(Products.Many(() => doc.DimStyles.BuiltInStyles))
            from found in IO.lift(styles.Find(row => Kind.Names.Equals(row.Name, name)).ToFin(Fault.Of(RhinoReason.Missing, name)))
            select found);

    public static RowEdit<DimensionStyle> SetLettering(RhinoDoc doc, StyleMetrics metrics) =>
        Rows.Write<DimensionStyle>(staged =>
            (from advance in Advance(staged)
             from resolution in IO.lift(Resolution.Validated(metrics.Resolution))
             let modelPerPage = Quantities.As(metrics.Scale.ToModel(Quantities.From(1d, doc.PageUnits)), doc.ModelUnits)
             from paper in use(() => LengthValue.Create(1d, doc.ModelUnitSystem, LengthValue.StringFormat.CleanProperFraction))
             from model in use(() => LengthValue.Create(modelPerPage, doc.ModelUnitSystem, LengthValue.StringFormat.CleanProperFraction))
             from scale in use(() => ScaleValue.Create(paper, model, ScaleValue.ScaleStringFormat.RatioFormat))
             from written in IO.lift(() => {
                 double Page(Length length) => Quantities.As(length, doc.PageUnits);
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
                     Digits(staged.DimensionLengthDisplay, resolution, staged.DimensionLengthDisplayUnit(doc.RuntimeSerialNumber)),
                     Digits(staged.AlternateDimensionLengthDisplay, resolution, staged.AlternateDimensionLengthDisplayUnit(doc.RuntimeSerialNumber)));
             })
             select written).Bracket());

    private static int Digits(DimensionStyle.LengthDisplay display, Resolution resolution, UnitSystem system) =>
        resolution.Precision(
            display is DimensionStyle.LengthDisplay.InchesFractional or DimensionStyle.LengthDisplay.FeetAndInches ? DistanceDisplayMode.Fractional : DistanceDisplayMode.Decimal,
            LengthUnit.FromKnownUnitSystem(system));

    private static IO<double> Advance(DimensionStyle staged) =>
        (from probe in use(() => staged.Duplicate())
         from sized in IO.lift(() => { (probe.TextHeight, probe.LineSpaceScale, probe.DimensionScale) = (1d, 1d, 1d); })
         from lines in Products.Of(() => TextEntity.Create("H\nH", Plane.WorldXY, probe, wrapped: false, rectWidth: 0d, rotationRadians: 0d))
         select lines.GetBoundingBox(accurate: true).Diagonal.Y - probe.TextHeight).Bracket();

    // --- [OVERRIDES]

    public static IO<Unit> Override(RhinoDoc doc, AnnotationBase annotation, Seq<Step<DimensionStyle>> steps) =>
        (from effective in Effective(doc, annotation, None)
         from child in Products.Of(() => effective.Duplicate("", Guid.Empty, annotation.DimensionStyleId))
         from edited in Edits.Apply(Stage.InPlace<DimensionStyle>(), child, steps)
         from assigned in Products.Accepted(() => annotation.SetOverrideDimStyle(edited))
         select assigned).Bracket();

    public static IO<Unit> Saved(RhinoDoc doc, AnnotationBase annotation) =>
        IO.lift(() => annotation.HasPropertyOverrides).Bind(overridden => when(overridden,
            (from parent in Parent(doc, annotation)
             from rooted in IO.lift(Fault.Unless(!parent.IsChild, RhinoReason.Unsupported, (parent.Name, parent.ParentId)))
             from effective in Effective(doc, annotation, Some(parent))
             from staged in use(Products.Of(() => effective.Duplicate(parent.Name, parent.Id, Guid.Empty)))
             from saved in Products.Accepted(() => doc.DimStyles.Modify(staged, parent.Index, quiet: true))
             from cleared in Products.Accepted(annotation.ClearPropertyOverrides)
             select cleared).Bracket()).As());

    // --- [CURRENT]

    public static IO<Unit> SetCurrent(RhinoDoc doc, ComponentRef<DimensionStyle> address) =>
        from style in Rows.Find(doc.DimStyles, address)
        from current in unless(doc.DimStyles.CurrentId == style.Id, Products.Accepted(() => doc.DimStyles.SetCurrent(style.Index, quiet: true))).As()
        select current;
}
