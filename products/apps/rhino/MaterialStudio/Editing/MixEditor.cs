using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Blend(string Step, MaterialRows Lots, MaterialRows Clays, Seq<(string Entry, string Title)> Names) {
    private const double Started = 0.1;

    internal static Seq<Blend> Of(MaterialDesign design)
        => design.Steps.Filter(static step => step.Record<material_fired_clay>().IsSome)
            .Map(step => (step.Key, Lots: design.Rows(step.Key, static (ref material_fired_clay clay) => ref clay.kiln.lots), Clays: design.Rows(step.Key, static (ref material_fired_clay clay) => ref clay.clays)))
            .Map(row => new Blend(row.Key, row.Lots, row.Clays, row.Lots.In<material_fired_lot>(design).Map(static (lot, index) => lot.Name.Map(static name => (name, name))
                .IfNone(() => (string.Create(CultureInfo.InvariantCulture, $"[{index}]"), string.Create(CultureInfo.CurrentCulture, $"Lot {index + 1}")))).Strict()))
            .Filter(static blend => !blend.Names.IsEmpty).Strict();

    private Key KeyOf(int index) => new Key.Path([new Key.Named(Step), new Key.Named(Names[index].Entry)]);

    // --- [SHARES]

    internal Option<Shares> Read(StudioState state)
        => from finish in state.Finish
           from shares in Lots.Weights(finish.Design)
           select toSeq(Range(0, int.Min(Names.Count, shares.Rows.Count))).Filter(index => state.Bench.Locked.Contains(KeyOf(index)))
               .Fold(shares, static (held, index) => held.Holding(index, held: true).IfFail(held));

    internal Fin<StudioState> Weighed(StudioState state, Shares shares)
        => Edited(state, Lots.Weigh(shares)).Map(next => next with {
            Bench = next.Bench with {
                Locked = Names.Zip(shares.Rows).Map((row, index) => (Key: KeyOf(index), row.Second.Held))
                    .Fold(next.Bench.Locked, static (locked, row) => row.Held ? locked.TryAdd(row.Key) : locked.Remove(row.Key)),
            },
        });

    private Fin<StudioState> Changed(StudioState state, Func<Shares, Fin<Shares>> change)
        => Read(state).ToFin(Fault.Of(RhinoReason.Missing, Step)).Bind(change).Bind(shares => Weighed(state, shares));

    private static Fin<StudioState> Edited(StudioState state, MaterialEdit edit)
        => StudioState.Designed.Changed(state, design => design.Edit(edit));

    // --- [ROWS]

    internal Seq<Row<StudioState>> Rows(MaterialDesign design) => [Bar, .. Names.Map((_, index) => Lot(index, design)), Clay];

    private Field<StudioState, Shares> Bar
        => Row.Of<StudioState, Shares>("Shares", Read, Weighed, key: Some<Key>(new Key.Named(Step)))
            .Drawn(bound => new ShareEditor(bound) { Lists = false, Face = index => new TrackSegment(KeyOf(index), Names[index].Title, 0f) })
            .Styled(row: Some<Func<FieldRow, FieldRow>>(static row => row with { Placement = LabelPlacement.Within })) with {
            Help = "Drag a boundary to trade one lot for its neighbor.",
        };

    private Field<StudioState, double> Lot(int index, MaterialDesign design)
        => Row.Of<StudioState, double>(Names[index].Title, state => Read(state).Bind(shares => shares.Rows.At(index)).Map(static row => row.Part),
            (state, part) => Changed(state, shares => shares.With(index, part)),
            state => new Domain<double>.Measured(Scale.Percent.Below(1d - Read(state).Map(shares => shares.Rows.Map((row, at) => at != index && row.Held ? row.Part : 0d).Sum(identity)).IfNone(0d))),
            Some(KeyOf(index))) with {
            Help = "Share of the bricks delivered. The others give way in proportion.",
            Folded = Some(new Group<StudioState>([
                Row.Of<StudioState, bool>("Keep this share", state => Read(state).Bind(shares => shares.Rows.At(index)).Map(static row => row.Held),
                    (state, held) => Changed(state, shares => shares.Holding(index, held)), key: Some(new Key.Named(nameof(Share.Held)).Under(KeyOf(index)))),
                .. Controls(Names[index].Entry, design),
            ])),
        };

    private Seq<Row<StudioState>> Controls(string lot, MaterialDesign design)
        => Seq(
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.stray), design, "Strays", "How far bricks of this lot depart from its color."),
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.temperature), design, "Heat", "Where the lot stood in the kiln. Hotter bricks are darker, harder and smaller, and bow more."),
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.spread), design, "Uneven heat", "How much the heat differed between bricks of this lot."),
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.reduction), design, "Starved of air", "Share of the firing without air, which turns red clay brown to black."),
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.clay), design, "Clay", "Clay the lot is made of."),
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.second), design, "Mixed with", "Second clay kneaded into it."),
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.mixture), design, "Of the second clay", "Share of that second clay."),
                Named(Lots.Control(lot, static (ref material_fired_lot held) => ref held.size), design, "Size varies", "How much the bricks differ in length and height."))
            .Somes().Map(static Row<StudioState> (field) => field.Under(StudioState.Designed)).Strict();

    private static Option<Field<MaterialDesign>> Named<T>(MaterialControl<T> control, MaterialDesign design, string name, string help) where T : notnull
        => control.Field(design).Map(field => field with { Name = name, Help = help });

    // --- [CLAYS]

    private Command<StudioState>.Choose<MaterialPreset> Clay
        => Row.Choose<StudioState, MaterialPreset>("Add a clay",
            _ => MaterialListing.Current.Record(nameof(material_clay)).ToSeq().Bind(static record => record.Presets)
                .Filter(preset => !Names.Exists(name => string.Equals(name.Entry, preset.Title, StringComparison.OrdinalIgnoreCase))),
            Added) with {
            Face = static (_, preset) => new Item<MaterialPreset>(preset.Title) { Section = preset.Family, Terms = preset.Synonyms, Note = preset.Source },
            Help = "The new lot starts at a tenth of the mix.",
        };

    private Fin<StudioState> Added(StudioState state, MaterialPreset clay)
        => from held in Read(state).ToFin(Fault.Of(RhinoReason.Missing, Step))
           from shares in held.Added(Started)
           from clays in Clays.Place
           from lots in Lots.Place
           from next in Edited(state, Clays.Add(clay.Title, new material_clay()) + MaterialEdit.Preset($"{clays}.{clay.Title}", clay.Name)
               + Lots.Add(clay.Title, new material_fired_lot()) + MaterialEdit.Choose($"{lots}.{clay.Title}.{nameof(material_fired_lot.clay)}", clay.Title) + Lots.Weigh(shares))
           select next;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MixEditor {
    internal static Group<StudioState> Mix { get; } = new() {
        Name = nameof(Mix),
        Shown = static state => state.Finish.Exists(static finish => !Blend.Of(finish.Design).IsEmpty),
        Content = static (snapshot, _) => snapshot.Targets.Head.Bind(static state => state.Finish).ToSeq()
            .Bind(static finish => Blend.Of(finish.Design).Bind(blend => blend.Rows(finish.Design))),
    };
}
