using System.Globalization;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;

namespace MaterialStudio.Repairs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RepairEvent(string Strokes, string Name, Option<(string Since, double Date)> Dated) {
    private string Basis => Name.LastIndexOf(' ') is > 0 and var at && int.TryParse(Name.AsSpan(at + 1), NumberStyles.None, CultureInfo.InvariantCulture, out _) ? Name[..at] : Name;

    internal static Seq<RepairEvent> Of(MaterialDesign design)
        => design.Fields.Filter(static field => field.Record<field_stroke>().IsSome).Bind(field => field.Name.ToSeq().Map(name => new RepairEvent(
            name, name.EndsWith($" {RepairPlan.Strokes}", StringComparison.Ordinal) ? name[..^(RepairPlan.Strokes.Length + 1)] : name,
            design.Fields.Choose(other => from since in other.Name
                                          from record in other.Record<field_combination>()
                                          where field.Following(since).Contains(nameof(field_stroke.width))
                                          select (since, (double)record.other.X)).Head))).Strict();

    internal static double Present(MaterialDesign design)
        => design.Step(RepairPlan.Years).Bind(static step => step.Record<field_value>()).Map(static held => (double)held.value.X).IfNone(0d);

    // --- [EDITS]

    internal static Fin<(MaterialDesign Design, string Strokes)> In(MaterialDesign design, RepairKind kind, RepairPlan plan)
        => Of(design).Find(held => RepairKind.Of(design, held.Name) == Some(kind) && held.Dated.Exists(dated => (float)dated.Date == (float)plan.Date)
                && (held.Name == plan.Name || held.Name.StartsWith($"{plan.Name} ", StringComparison.Ordinal))).Match(
            Some: held => Fin.Succ((design, held.Strokes)),
            None: () => {
                RepairPlan fresh = plan with { Design = design, Name = Unused(design, plan.Name) };
                return from laid in design.Edit(fresh.Dated + kind.Lay(fresh))
                       from ordered in Ordered(laid, fresh.Name, plan.Date)
                       select (ordered, fresh.Named(RepairPlan.Strokes));
            });

    internal Fin<MaterialDesign> At(MaterialDesign design, double date)
        => Dated.ToFin(Fault.Of(RhinoReason.Missing, Name))
            .Bind(dated => design.Edit(MaterialEdit.Set($"{dated.Since}.{nameof(field_combination.other)}", date, date, date, date)))
            .Bind(moved => Ordered(moved, Name, date));

    internal Fin<(MaterialDesign Design, string Strokes)> Again(MaterialDesign design, RepairPlan plan)
        => from kind in RepairKind.Of(design, Name).ToFin(Fault.Of(RhinoReason.Unsupported, Name))
           let made = design.Lifted(StageList.With(Name).Place).Bind(static part => part.Steps.Filter(static step => step.Place.StartsWith($"{StageList.Formed.Place}[", StringComparison.Ordinal)
               && step.Place.EndsWith(']') && !step.Place.Contains('.', StringComparison.Ordinal)).Last.Match(
                   Some: age => part.Edit(MaterialEdit.Remove(age.Place)), None: () => part)).ToOption().Filter(static part => !part.Steps.IsEmpty)
           from found in In(design, kind, plan with { Name = Basis, Material = made })
           select found;

    internal Fin<MaterialDesign> Removed(MaterialDesign design)
        => design.Edit([.. design.Step(Name).ToSeq().Map(_ => MaterialEdit.Remove(Name)),
            .. design.Fields.Choose(static field => field.Name).Filter(field => field.StartsWith($"{Name} ", StringComparison.Ordinal)).Rev().Map(static field => MaterialEdit.Remove($"fields.{field}"))]);

    private static Fin<MaterialDesign> Ordered(MaterialDesign design, string name, double date)
        => design.Step(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(own => {
            string list = own.Place[..own.Place.LastIndexOf('[')];
            return design.Edit(MaterialEdit.Move(name, toSeq(Of(design).Filter(held => held.Name != name && held.Dated.Exists(dated => dated.Date > date))
                    .Bind(held => design.Step(held.Name).ToSeq().Filter(step => step.Place.StartsWith($"{list}[", StringComparison.Ordinal)).Map(step => (step.Place, held.Dated)))
                    .OrderBy(static row => row.Dated.Map(static dated => dated.Date).IfNone(double.PositiveInfinity))).Head
                .Map(static row => row.Place).IfNone($"{list}[]")));
        });

    private static string Unused(MaterialDesign design, string name)
        => Enumerable.InfiniteSequence(2, 1).Select(number => $"{name} {number}").Prepend(name)
            .First(candidate => design.Step(candidate).IsNone && design.Step($"{candidate} {RepairPlan.Strokes}").IsNone);
}
