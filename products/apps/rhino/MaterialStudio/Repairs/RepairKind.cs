using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;

namespace MaterialStudio.Repairs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class RepairKind {
    public static readonly RepairKind Repoint = new("Repoint", "New lime mortar in every joint the brush runs over.", takesMaterial: false, takesBricks: false, static step => step.Record<material_joint_filler>().IsSome,
        static plan => MaterialEdit.Add(plan.Name, MaterialPresets.material_joint_filler_flush)
            + plan.Second(() => MaterialEdit.Add(plan.Named("mortar"), MaterialPresets.material_matrix_lime_mortar, StageList.With(plan.Name)))
            + plan.Within(static (ref material_joint_filler joint) => ref joint.share));

    public static readonly RepairKind NewBricks = new("New bricks", "The same bricks from another load, laid in the same bond.", takesMaterial: false, takesBricks: true, static step => step.Record<material_mixture>().IsSome,
        static plan => MaterialEdit.Add(plan.Name, new material_mixture { contrast = 1f })
            + plan.Second(plan.Redrawn)
            + plan.Within(static (ref material_mixture bricks) => ref bricks.share));

    public static readonly RepairKind AnotherMaterial = new("Another material", "A coat of another material over the wall, proud of it by its thickness.", takesMaterial: true, takesBricks: true, static step => step.Record<material_layer>().IsSome,
        static plan => MaterialEdit.Add(plan.Name, new material_layer { thickness = (float)plan.Thickness.Meters.ToDouble(), leveling = 0.7f, blend = 0.001f })
            + plan.Second(static () => MaterialEdit.Empty)
            + plan.Within(static (ref material_layer coat) => ref coat.share));

    public static readonly RepairKind Clean = new("Clean", "Takes off the years of dirt there. A light hand leaves some of them.", takesMaterial: false, takesBricks: false, static step => step.Record<material_adjustment>().IsSome,
        static plan => plan.Lightly + plan.Aged(plan.Name, StageList.Formed, plan.Named(RepairPlan.Left)) + plan.Within(static (ref material_adjustment years) => ref years.share));

    public static readonly RepairKind Dirt = new("Dirt", "Soot and dust that gather from that year on. Press harder for more.", takesMaterial: false, takesBricks: false, static step => step.Record<material_dust>().IsSome,
        static plan => MaterialEdit.Add(plan.Name, MaterialPresets.material_dust_city_sill, StageList.Weathered)
            + plan.Design.Control(plan.Name, static (ref material_dust dust) => ref dust.years).Follow(plan.Named(RepairPlan.Since))
            + plan.Covered(static (ref material_dust dust) => ref dust.fall, MaterialPresets.material_dust_city_sill.Value.fall));

    internal string Title { get; }
    internal string Help { get; }
    internal bool TakesMaterial { get; }
    internal bool TakesBricks { get; }

    [UseDelegateFromConstructor]
    internal partial bool Lays(MaterialStep step);

    [UseDelegateFromConstructor]
    internal partial MaterialEdit Lay(RepairPlan plan);

    internal static Option<RepairKind> Of(MaterialDesign design, string name)
        => design.Step(name).Bind(static step => toSeq(Items).Find(kind => kind.Lays(step)));
}

internal sealed record RepairPlan(MaterialDesign Design, string Name, double Date) {
    internal const string Years = "years";
    internal const string Since = "since";
    internal const string Strokes = "strokes";
    internal const string Left = "left";

    private const string Bare = "beyond";
    private const string Cover = "cover";
    private const float Felt = 0.1f;
    private const float Feather = 0.01f;
    private const double Border = 0.002;
    private const double Day = 1d / 365.25d;
    private const float Span = 50f;

    internal Option<MaterialDesign> Material { get; init; }
    internal UnitsNet.Length Thickness { get; init; }
    internal bool WholeBricks { get; init; }

    internal string Named(string part) => $"{Name} {part}";

    private Option<double> Course
        => Conversions.Present(WholeBricks, Design.Controls<material_units>().Choose(units => units.Read(Design)).Map(static units => (double)units.size.Y).Filter(static height => height > 0d).Head).Flatten();

    // --- [FIELDS]

    internal MaterialEdit Dated
        => (Design.Step(Years).IsSome ? MaterialEdit.Empty : MaterialEdit.Field(Years, new field_value { most = Span, unit = parameter_unit.year }))
            + MaterialEdit.Field(Named(Since), new field_combination { operation = field_operation.difference, other = new Vector4((float)Date), share = 1f })
            + MaterialEdit.Set($"{Named(Since)}.{nameof(field_combination.first)}", Years)
            + MaterialEdit.Field(Named(Strokes), new field_stroke { width = 1f, reach = Felt + (float)Course.IfNone(0d) })
            + Design.Control(Named(Strokes), static (ref field_stroke stroke) => ref stroke.width).Follow(Named(Since), (-Day, 0f), (-Day, 1f));

    internal MaterialEdit Lightly
        => MaterialEdit.Field(Named(Left), new field_combination { operation = field_operation.over, mask_lane = FieldLane.Z, share = 1f })
            + MaterialEdit.Set($"{Named(Left)}.{nameof(field_combination.first)}", Years)
            + MaterialEdit.Set($"{Named(Left)}.{nameof(field_combination.second)}", Named(Since))
            + MaterialEdit.Set($"{Named(Left)}.{nameof(field_combination.mask)}", Named(Strokes));

    // --- [CONTROLS]

    internal MaterialEdit Within<TStage>(MaterialMember<TStage, float> share) where TStage : unmanaged {
        Option<double> course = Course;
        double edge = course.Map(static height => height / 2d).IfNone(0d);
        return Design.Control(Name, share).Follow(Named(Strokes), new Response<float>(new Knot<float>(edge - Border, 1f), new Knot<float>(edge + Border, 0f)) { Blend = ResponseBlend.Linear },
            FieldLane.X, course.IsSome ? field_reach.piece : field_reach.texel);
    }

    internal MaterialEdit Covered<TStage>(MaterialMember<TStage, float> amount, float most) where TStage : unmanaged
        => MaterialEdit.Field(Named(Bare), new field_combination { operation = field_operation.above, softness = Feather, share = 1f })
            + MaterialEdit.Set($"{Named(Bare)}.{nameof(field_combination.first)}", Named(Strokes))
            + MaterialEdit.Field(Named(Cover), new field_combination { operation = field_operation.over, first_lane = FieldLane.Z, share = 1f })
            + MaterialEdit.Set($"{Named(Cover)}.{nameof(field_combination.first)}", Named(Strokes))
            + MaterialEdit.Set($"{Named(Cover)}.{nameof(field_combination.mask)}", Named(Bare))
            + Design.Control(Name, amount).Follow(Named(Cover), (0d, 0f), (1d, most));

    // --- [SURFACES]

    internal MaterialEdit Second(Func<MaterialEdit> usual)
        => Material.Map(part => MaterialEdit.Lay(Renamed(part), StageList.With(Name))).IfNone(usual) + Aged(Named("age"), StageList.With(Name), Named(Since));

    internal MaterialEdit Aged(string stage, StageList list, string years)
        => MaterialEdit.Add(stage, new material_adjustment { property = MaterialProperty.Age, operation = field_operation.least, share = 1f }, list)
            + Design.Control(stage, static (ref material_adjustment age) => ref age.value).Follow(years);

    internal MaterialEdit Redrawn()
        => (from wall in Design.Lifted(StageList.Formed.Place)
            from plain in wall.Edit([.. RepairEvent.Of(wall).Filter(held => wall.Step(held.Name).IsSome).Map(static held => MaterialEdit.Remove(held.Name))])
            let bonds = plain.Controls<material_units>().Choose(static units => units.Place.ToOption()).Strict()
            from drawn in plain.Edit([.. from step in plain.Steps
                                         from path in step.Draws
                                         where !bonds.Exists(bond => $"{step.Key}.{path}".StartsWith($"{bond}.", StringComparison.Ordinal))
                                         from seed in step.Lanes(path).Bind(static lanes => lanes.Head).ToSeq()
                                         select MaterialEdit.Set($"{step.Place}.{path}", seed + 1d)])
            select MaterialEdit.Lay(Renamed(drawn), StageList.With(Name))).IfFail(MaterialEdit.Empty);

    private MaterialDesign Renamed(MaterialDesign part)
        => part.Edit([.. from step in part.Steps
                         from name in step.Name.ToSeq()
                         where !step.Place.StartsWith("chains.", StringComparison.Ordinal)
                         select MaterialEdit.Rename(step.Place, Named(name))]).IfFail(part);
}
