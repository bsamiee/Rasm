using System.Globalization;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;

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
            + plan.Covered(static (ref material_dust dust) => ref dust.fall, MaterialPresets.material_dust_city_sill));

    internal string Title { get; }
    internal string Help { get; }
    internal bool TakesMaterial { get; }
    internal bool TakesBricks { get; }

    [UseDelegateFromConstructor]
    internal partial bool Lays(MaterialStep step);

    [UseDelegateFromConstructor]
    internal partial MaterialEdit Lay(RepairPlan plan);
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

    internal Option<(string Name, MaterialDesign Design)> Material { get; init; }
    internal UnitsNet.Length Thickness { get; init; }
    internal bool WholeBricks { get; init; }

    internal string Named(string part) => $"{Name} {part}";

    internal static bool Holds(string name, string field)
        => field.Length > name.Length && field[name.Length] is ' ' && field.StartsWith(name, StringComparison.Ordinal)
            && field.AsSpan(name.Length + 1) is Since or Strokes or Left or Bare or Cover;

    internal RepairLook Look(RepairKind kind)
        => new(Some(kind), Material.Map(static coat => coat.Name), Some(Reach), Conversions.Present(kind.TakesMaterial, (float)Thickness.Meters.ToDouble()));

    private float Reach => Felt + (float)Course.IfNone(0d);

    private Option<double> Course
        => Conversions.Present(WholeBricks, Design.Controls<material_units>().Choose(units => units.Read(Design)).Map(static units => (double)units.size[1]).Filter(static height => height > 0d).Head).Flatten();

    // --- [FIELDS]

    internal static MaterialEdit Clock(MaterialDesign design, float most)
        => design.Step(Years).IsSome ? MaterialEdit.Empty : MaterialEdit.Field(Years, new field_value { most = most, unit = parameter_unit.year });

    internal static Option<field_value> Clock(MaterialDesign design) => design.Step(Years).Bind(static step => step.Record<field_value>());

    internal static MaterialControl<Vector4> Age(MaterialDesign design) => design.Control(Years, static (ref field_value held) => ref held.value);

    internal MaterialEdit Dated
        => Clock(Design, 50f)
            + MaterialEdit.Field(Named(Since), named => named(Years) - (float)Date)
            + MaterialEdit.Field(Named(Strokes), new field_stroke { width = 1f, reach = Reach })
            + Design.Control(Named(Strokes), static (ref field_stroke stroke) => ref stroke.width).Follow(Named(Since), (-Day, 0f), (-Day, 1f));

    internal MaterialEdit Lightly
        => MaterialEdit.Field(Named(Left), named => Field.Lerp(named(Years), named(Named(Since)), named(Named(Strokes)).Z));

    // --- [CONTROLS]

    internal MaterialEdit Within<TStage>(MaterialMember<TStage, float> share) where TStage : unmanaged {
        Option<double> course = Course;
        double edge = course.Map(static height => height / 2d).IfNone(0d);
        return Design.Control(Name, share).Follow(Named(Strokes), new Response<float>(new Knot<float>(edge - Border, 1f), new Knot<float>(edge + Border, 0f)) { Blend = ResponseBlend.Linear },
            FieldLane.X, course.IsSome ? FieldReach.Piece : FieldReach.Texel);
    }

    internal MaterialEdit Covered<TStage>(MaterialMember<TStage, float> amount, MaterialPreset usual) where TStage : unmanaged
        => MaterialEdit.Field(Named(Bare), named => Field.Above(named(Named(Strokes)), 0f, Feather))
            + MaterialEdit.Field(Named(Cover), named => Field.Lerp(named(Named(Strokes)).Z, 0f, named(Named(Bare))))
            + usual.Read(amount).Map(most => Design.Control(Name, amount).Follow(Named(Cover), (0d, 0f), (1d, most))).IfNone(MaterialEdit.Empty);

    // --- [SURFACES]

    internal MaterialEdit Second(Func<MaterialEdit> usual)
        => Material.Map(coat => MaterialEdit.Lay(Renamed(coat.Design), StageList.With(Name)) + MaterialEdit.Set($"{Name}.source", coat.Name)).IfNone(usual) + Aged(Named("age"), StageList.With(Name), Named(Since));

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
                         where step.Chain.IsNone
                         select MaterialEdit.Rename(step.Place, Named(name))]).IfFail(part);
}

internal sealed record RepairLook(Option<RepairKind> Kind, Option<string> Coat, Option<float> Reach, Option<float> Thickness);

internal sealed record RepairEvent(string Strokes, string Name, Option<(string Since, double Date)> Dated) {

    internal static Seq<RepairEvent> Of(MaterialDesign design)
        => design.Fields.Filter(static field => field.Record<field_stroke>().IsSome).Bind(field => field.Name.ToSeq().Map(name => new RepairEvent(
            name, name.EndsWith($" {RepairPlan.Strokes}", StringComparison.Ordinal) ? name[..^(RepairPlan.Strokes.Length + 1)] : name,
            field.Reads.Filter(static read => string.Equals(read.Path, nameof(field_stroke.width), StringComparison.Ordinal))
                .Choose(read => from source in design.Step(read.Field)
                                from since in source.Name
                                from record in source.Record<field_combination>()
                                select (since, (double)record.other.X)).Head))).Strict();

    private RepairLook Look(MaterialDesign design) {
        Option<MaterialStep> own = design.Step(Name);
        Option<material_layer> coat = own.Bind(static step => step.Record<material_layer>());
        return new(own.Bind(static step => toSeq(RepairKind.Items).Find(kind => kind.Lays(step))),
            own.Filter(_ => coat.IsSome).Bind(static step => step.Entry("")).Bind(static entry => entry.Source),
            design.Step(Strokes).Bind(static step => step.Record<field_stroke>()).Map(static stroke => stroke.reach), coat.Map(static held => held.thickness));
    }

    private static Option<RepairEvent> Standing(MaterialDesign design, RepairLook look, double date)
        => Of(design).Find(held => held.Dated.Exists(dated => (float)dated.Date == (float)date) && held.Look(design) == look);

    // --- [EDITS]

    internal static Fin<(MaterialDesign Design, string Strokes)> In(MaterialDesign design, RepairKind kind, RepairPlan plan)
        => Standing(design, plan.Look(kind), plan.Date).Match(
            Some: held => (design, held.Strokes),
            None: () => {
                RepairPlan fresh = plan with { Design = design, Name = Unused(design, plan.Name) };
                return from laid in design.Edit(fresh.Dated + kind.Lay(fresh))
                       from ordered in Ordered(laid, fresh.Name, plan.Date)
                       select (ordered, fresh.Named(RepairPlan.Strokes));
            });

    internal Fin<MaterialDesign> At(MaterialDesign design, double date)
        => Dated.ToFin(Fault.Of(RhinoReason.Missing, Name))
            .Bind(dated => design.Edit(design.Control(dated.Since, static (ref field_combination held) => ref held.other).Set(new Vector4((float)date))))
            .Bind(moved => Ordered(moved, Name, date));

    internal Fin<(MaterialDesign Design, string Strokes)> Again(MaterialDesign design, double date)
        => Standing(design, Look(design), date).Match(Some: held => (design, held.Strokes), None: () => Copied(design, date));

    private Fin<(MaterialDesign Design, string Strokes)> Copied(MaterialDesign design, double date) {
        string basis = Name.LastIndexOf(' ') is > 0 and var at && int.TryParse(Name.AsSpan(at + 1), NumberStyles.None, CultureInfo.InvariantCulture, out _) ? Name[..at] : Name;
        string name = Unused(design, basis);
        return from own in design.Step(Name).ToFin(Fault.Of(RhinoReason.Missing, Name))
               from part in design.Lifted(Name)
               from called in part.Edit([
                   .. toSeq(part.Steps.DistinctBy(static step => step.Place, StringComparer.Ordinal)).Filter(static step => step.Chain.IsNone)
                       .Bind(step => step.Name.ToSeq().Map(held => MaterialEdit.Rename(step.Place, Called(part, held)))),
                   .. part.Fields.Filter(field => RepairPlan.Holds(Name, field.Key)).Map(field => MaterialEdit.Rename(field.Place, Called(part, field.Key))),
               ])
               from laid in design.Edit(MaterialEdit.Lay(called, place: own.Place))
               let made = new RepairEvent(Called(part, Strokes), name, Dated.Map(dated => (Called(part, dated.Since), date)))
               from dated in made.At(laid, date)
               select (dated, made.Strokes);

        string Called(MaterialDesign part, string held)
            => string.Equals(held, Name, StringComparison.Ordinal) || held.StartsWith($"{Name} ", StringComparison.Ordinal) ? name + held[Name.Length..]
                : MaterialDesign.Unused(held, taken => design.Step(taken).IsSome || part.Step(taken).IsSome);
    }

    internal Fin<MaterialDesign> Removed(MaterialDesign design)
        => design.Edit([.. design.Step(Name).ToSeq().Map(_ => MaterialEdit.Remove(Name)),
            .. design.Fields.Filter(field => RepairPlan.Holds(Name, field.Key)).Rev().Map(static field => MaterialEdit.Remove(field.Place))]);

    private static Fin<MaterialDesign> Ordered(MaterialDesign design, string name, double date)
        => from own in design.Step(name).ToFin(Fault.Of(RhinoReason.Missing, name))
           from end in Some(own.Place.LastIndexOf('[')).Filter(static at => at >= 0).ToFin(Fault.Of(RhinoReason.Invalid, own.Place))
           let list = own.Place[..(end + 1)]
           let next = (from held in Of(design).AsEnumerable()
                       where !string.Equals(held.Name, name, StringComparison.Ordinal)
                       from dated in held.Dated.AsEnumerable()
                       where dated.Date > date
                       from step in design.Step(held.Name).AsEnumerable()
                       where step.Place.StartsWith(list, StringComparison.Ordinal) && step.Place.LastIndexOf('[') == end
                       orderby dated.Date
                       select step.Place).FirstOrDefault($"{list}]")
           from moved in design.Edit(MaterialEdit.Move(name, next))
           select moved;

    private static string Unused(MaterialDesign design, string name)
        => MaterialDesign.Unused(name, taken => design.Step(taken).IsSome || design.Step($"{taken} {RepairPlan.Strokes}").IsSome);
}
