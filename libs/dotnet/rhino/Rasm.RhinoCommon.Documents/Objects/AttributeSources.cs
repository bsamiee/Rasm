using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union Sourced<TSource, T>(TSource, T) where TSource : struct, Enum where T : notnull {
    internal static Sourced<TSource, T> Of((TSource Source, T Value) held, TSource own)
        => EqualityComparer<TSource>.Default.Equals(held.Source, own) ? held.Value : held.Source;

    internal bool Matches((TSource Source, T Value) held, TSource own)
        => this switch {
            TSource source => EqualityComparer<TSource>.Default.Equals(held.Source, source),
            T value => EqualityComparer<TSource>.Default.Equals(held.Source, own) && Conversions.Same(held.Value, value),
        };

    internal Fin<(TSource Source, T Value)> Over((TSource Source, T Value) held, TSource own)
        => this switch {
            TSource source => Conversions.Known(source).Map(known => (known, held.Value)),
            T value => Fin.Succ((own, value)),
        };
}

public readonly union ObjectSectionStyle(ObjectSectionAttributesSource, ComponentRef<SectionStyle>, SectionStyle) {
    public static IO<ObjectSectionStyle> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => Optional(attributes.GetCustomSectionStyle()))).Map(custom =>
            (custom.Map<ObjectSectionStyle>(static style => style)
                || Conversions.Present(attributes.SectionStyleIndex)
                    .Filter(_ => attributes.SectionAttributesSource is ObjectSectionAttributesSource.FromObject)
                    .Map<ObjectSectionStyle>(static index => new ComponentRef<SectionStyle>(index)))
            .IfNone(() => attributes.SectionAttributesSource));

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged) {
        return this switch {
            ObjectSectionAttributesSource source => IO.lift(Conversions.Known(source)).Bind(known => Listed(known, RhinoMath.UnsetIntIndex)),
            ComponentRef<SectionStyle> address => SectionStyles.Table.Find(doc, address).Bind(row => Listed(ObjectSectionAttributesSource.FromObject, row.Index)),
            SectionStyle custom => Listed(ObjectSectionAttributesSource.FromObject, RhinoMath.UnsetIntIndex) >> IO.lift(() => staged.SetCustomSectionStyle(custom)),
        };

        IO<Unit> Listed(ObjectSectionAttributesSource source, int index)
            => IO.lift(() => {
                staged.RemoveCustomSectionStyle();
                (staged.SectionAttributesSource, staged.SectionStyleIndex) = (source, index);
            });
    }
}

public readonly union ObjectMaterial(ObjectMaterialSource, ComponentRef<Material>, Guid) {
    public static IO<ObjectMaterial> Read(RhinoObject owner)
        => IO.lift(ObjectMaterial () => owner.Attributes.MaterialSource switch {
            ObjectMaterialSource.MaterialFromObject =>
                (Optional(owner.RenderMaterial).Map<ObjectMaterial>(static material => material.Id)
                    || Conversions.Present(owner.Attributes.MaterialIndex).Map<ObjectMaterial>(static index => new ComponentRef<Material>(index)))
                .IfNone(static () => ObjectMaterialSource.MaterialFromObject),
            ObjectMaterialSource.MaterialFromLayer or ObjectMaterialSource.MaterialFromParent => owner.Attributes.MaterialSource,
        }).OnMainThread;

    public static IO<HashMap<ComponentIndex, Guid>> Assignments(RhinoObject owner, ComponentIndex part)
        => IO.lift(() => toHashMap((part.IsSet switch {
            true => Seq(part),
            false => part.Cons(Conversions.Rows(owner.SubobjectMaterialComponents)),
        }).Choose(component => Optional(owner.GetRenderMaterial(component)).Map(material => (component, material.Id))))).OnMainThread;

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged) {
        return this switch {
            ObjectMaterialSource source => IO.lift(Conversions.Known(source)).Bind(known => Listed(known, -1)),
            ComponentRef<Material> address => address.Find(doc.Materials).Bind(row => Listed(ObjectMaterialSource.MaterialFromObject, row.Index)),
            Guid content => IO.lift(() => Conversions.Required(doc.RenderMaterials.Find(content), subject: content)).Bind(material =>
                toSeq(doc.Materials).Find(row => !row.IsDeleted && row.RenderMaterialInstanceId == content).Match(
                    Some: row => Listed(ObjectMaterialSource.MaterialFromObject, row.Index),
                    None: () => IO.lift(() => {
                        staged.MaterialIndex = -1;
                        staged.RenderMaterial = material;
                        return Fault.Unless(staged.MaterialIndex >= 0, RhinoReason.Declined, content);
                    }))),
        };

        IO<Unit> Listed(ObjectMaterialSource source, int index) => IO.lift(() => { (staged.MaterialSource, staged.MaterialIndex) = (source, index); });
    }
}

public sealed record HatchAppearance(
    Option<Color> BackgroundDisplay = default,
    Option<Color> BackgroundPrint = default,
    bool BoundaryVisible = false,
    Option<Sourced<ItemColorSource, Color>> BoundaryColor = default,
    Option<Sourced<ItemColorSource, Color>> BoundaryPlotColor = default,
    Option<PlotWeight> BoundaryWeight = default) {
    public static HatchAppearance Of(ObjectAttributes attributes)
        => new(
            Conversions.Present(attributes.HatchBackgroundFillColor),
            Conversions.Present(attributes.HatchBackgroundFillPrintColor),
            attributes.HatchBoundaryVisible,
            Sourced<ItemColorSource, Color>.Of(Display(attributes), ItemColorSource.ColorCustom),
            Sourced<ItemColorSource, Color>.Of(Print(attributes), ItemColorSource.ColorCustom),
            PlotWeight.FromSection(attributes.HatchBoundaryPlotWeightMillimeters));

    public bool Matches(ObjectAttributes row)
        => Filled(BackgroundDisplay, row.HatchBackgroundFillColor)
            && Filled(BackgroundPrint, row.HatchBackgroundFillPrintColor)
            && row.HatchBoundaryVisible == BoundaryVisible
            && BoundaryColor.ForAll(color => color.Matches(Display(row), ItemColorSource.ColorCustom))
            && BoundaryPlotColor.ForAll(color => color.Matches(Print(row), ItemColorSource.ColorCustom))
            && PlotWeight.FromSection(row.HatchBoundaryPlotWeightMillimeters) == BoundaryWeight;

    internal Fin<Unit> Apply(ObjectAttributes staged)
        => (BoundaryColor.Traverse(color => color.Over(Display(staged), ItemColorSource.ColorCustom)).As(),
            BoundaryPlotColor.Traverse(color => color.Over(Print(staged), ItemColorSource.ColorCustom)).As())
            .Apply((display, print) => {
                staged.HatchBackgroundFillColor = BackgroundDisplay.IfNone(Color.Transparent);
                staged.HatchBackgroundFillPrintColor = BackgroundPrint.IfNone(Color.Transparent);
                staged.HatchBoundaryVisible = BoundaryVisible;
                display.Iter(next => (staged.HatchBoundaryColorSource, staged.HatchBoundaryColor) = next);
                print.Iter(next => (staged.HatchBoundaryPlotColorSource, staged.HatchBoundaryPlotColor) = next);
                staged.HatchBoundaryPlotWeightMillimeters = PlotWeight.ToSection(BoundaryWeight);
                return unit;
            }).As();

    private static bool Filled(Option<Color> wanted, Color held) => wanted.Map(static color => color.ToArgb()) == Conversions.Present(held).Map(static color => color.ToArgb());

    private static (ItemColorSource, Color) Display(ObjectAttributes row) => (row.HatchBoundaryColorSource, row.HatchBoundaryColor);

    private static (ItemColorSource, Color) Print(ObjectAttributes row) => (row.HatchBoundaryPlotColorSource, row.HatchBoundaryPlotColor);
}
