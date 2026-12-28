using System.Globalization;
using System.Numerics;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Media;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LotColors(MaterialDesign Design, HashMap<Key, Unicolour> Colors);

internal sealed record WallOrder(OrderedWalls Of, Fin<Seq<MaterialOrder>> Orders) {
    internal Seq<(Option<string> Lot, int Count)> Lots
        => toSeq(Orders.IfFail([]).Bind(static order => order.Bought).GroupBy(static bought => bought.Lot.Bind(static lot => lot.Name))
            .Select(static lot => (lot.Key, lot.Sum(static bought => bought.Count)))).Strict();
}

internal sealed record OrderedWalls(MaterialDesign Design, UnitsNet.Length Formed, Seq<(SurfaceTarget Target, uint Revision)> Walls, Option<(double Along, double Up, double Return)> Start) {
    internal static OrderedWalls Of(StudioState state, MaterialFinish finish)
        => new(finish.Design, finish.Formed, state.Selected.Map(static row => (row.Target, row.Revision)).Strict(), state.Bench.SettingOut.Map(static held => (held.Along, held.Up, held.Return)));
}

internal sealed record Blend(MaterialPart<material_units> Units, Option<(MaterialRows Lots, MaterialRows Clays)> Kiln, Seq<(string Entry, string Title)> Names) {
    private const double Started = 0.1;
    private const int Texels = 128;

    internal MaterialRows Lots { get; } = Units.Rows(static (ref material_units units) => ref units.lots);
    private MaterialControl<Vector2> Pack { get; } = Units.Part(static (ref material_units units) => ref units.gathering).Control(static (ref material_gathering gathering) => ref gathering.pack);

    internal static Seq<Blend> Of(MaterialDesign design)
        => design.Parts<material_units>()
            .Map(units => new Blend(units, Fired(design, units.Step), units.Rows(static (ref material_units held) => ref held.lots).In<material_lot>(design).Map(static (lot, index) => lot.Name.Map(static name => (name, LocalText.Culture.TextInfo.ToTitleCase(name)))
                .IfNone(() => (string.Create(CultureInfo.InvariantCulture, $"[{index}]"), string.Create(LocalText.Culture, $"Lot {index + 1}")))).Strict()))
            .Filter(static blend => !blend.Names.IsEmpty).Strict();

    private static Option<(MaterialRows Lots, MaterialRows Clays)> Fired(MaterialDesign design, string step)
        => design.Step(step).Bind(static held => held.Record<material_fired_clay>()).Map(_ =>
            (design.Rows(step, static (ref material_fired_clay clay) => ref clay.kiln.lots), design.Rows(step, static (ref material_fired_clay clay) => ref clay.clays)));

    private Key Home => new Key.Named(Lots.Place.IfFail(Lots.Step));

    private Key KeyOf(string row) => new Key.Named(row).Under(Home);

    private Key KeyOf(int index) => KeyOf(Names[index].Entry);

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
        => Read(state).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step)).Bind(change).Bind(shares => Weighed(state, shares));

    private static Fin<StudioState> Edited(StudioState state, MaterialEdit edit)
        => StudioState.Designed.Changed(state, design => design.Edit(edit));

    // --- [COLORS]

    internal Option<Unicolour> Colored(StudioState state, string lot)
        => Names.Map(static (name, index) => (name.Entry, Index: index)).Find(row => string.Equals(row.Entry, lot, StringComparison.Ordinal))
            .Bind(row => state.Bench.Colors.Bind(held => held.Colors.Find(KeyOf(row.Index))));

    internal Fin<MaterialDesign> Alone(MaterialDesign design, Option<int> lot = default)
        => Shares.Of(Names.Map((_, index) => lot.ForAll(held => held == index) ? 1d : 0d).Strict()).Bind(shares => design.Edit(Lots.Weigh(shares)));

    internal IO<Seq<(Key Lot, Unicolour Color)>> Colored(RhinoDoc doc, MaterialFinish finish)
        => Names.Map((_, index) => index).MapM(index =>
                from alone in IO.lift(Alone(finish.Design, Some(index)))
                from source in (finish with { Design = alone }).Maps(Some(doc))
                from extent in IO.lift(PixelExtent.Validated(Texels, Texels))
                from color in MaterialBake.InBackground(source.Read(extent, [material_property.@base, material_property.edge_distance]).Bind(static maps => IO.lift(() => Mean(maps))))
                select color.Map(held => (KeyOf(index), held)))
            .Map(static rows => rows.Somes().Strict());

    private static Option<Unicolour> Mean(MaterialMaps maps)
        => (maps.Plane(material_property.@base), maps.Plane(material_property.edge_distance)).Apply(static (colors, edges) => Enumerable.Range(0, Texels * Texels)
                .Where(index => edges[index].X < 0f).Aggregate(Vector4.Zero, (sum, index) => sum + new Vector4(colors[index].AsVector3() * colors[index].W, 1f))).As()
            .Filter(static sum => sum.W > 0f).Map(static sum => new Unicolour(ColourSpace.RgbLinear, sum.X / sum.W, sum.Y / sum.W, sum.Z / sum.W));

    // --- [ROWS]

    internal Seq<Row<StudioState>> Rows(StudioState state, MaterialDesign design)
        => [Bar(state), .. Names.Map((_, index) => Lot(index, design)), .. Kiln.Map<Row<StudioState>>(kiln => Clay(kiln.Lots, kiln.Clays)).ToSeq(), Order];

    private Field<StudioState, Shares> Bar(StudioState state) {
        HashMap<Key, Unicolour> colors = state.Bench.Colors.Map(static held => held.Colors).IfNone([]);
        return Row.Of<StudioState, Shares>("Shares", Read, Weighed, key: Some(Home))
            .Drawn(bound => new ShareEditor(bound) {
                Lists = false,
                Face = index => new TrackSegment(KeyOf(index), Names[index].Title, 0f) { Color = colors.Find(KeyOf(index)).Map<ColorValue>(static color => new ColorValue.Fixed(color)) },
            })
            .Styled(row: Some<Func<FieldRow, FieldRow>>(static row => row with { Placement = LabelPlacement.Within })) with {
            Help = "Drag a boundary to trade one lot for its neighbor.",
        };
    }

    private Field<StudioState, double> Lot(int index, MaterialDesign design)
        => Row.Of<StudioState, double>(Names[index].Title, state => Read(state).Bind(shares => shares.Rows.At(index)).Map(static row => row.Part),
            (state, part) => Changed(state, shares => shares.With(index, part)),
            state => new Domain<double>.Measured(Scale.Percent.Below(1d - Read(state).Map(shares => shares.Rows.Map((row, at) => at != index && row.Held ? row.Part : 0d).Sum(identity)).IfNone(0d))),
            Some(KeyOf(index))) with {
            Help = "Share of the bricks delivered. The others give way in proportion.",
            Folded = Some(new Group<StudioState>([
                Row.Of<StudioState, bool>("Keep this share", state => Read(state).Bind(shares => shares.Rows.At(index)).Map(static row => row.Held),
                    (state, held) => Changed(state, shares => shares.Holding(index, held)), key: Some(new Key.Named(nameof(Share.Held)).Under(KeyOf(index)))),
                .. Kiln.ToSeq().Bind(kiln => Controls(kiln.Lots, Names[index].Entry, design)),
            ])),
        };

    private static Seq<Row<StudioState>> Controls(MaterialRows fired, string lot, MaterialDesign design)
        => Seq(
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.stray), design, "Strays", "How far bricks of this lot depart from its color."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.temperature), design, "Heat", "Where the lot stood in the kiln. Hotter bricks are darker, harder and smaller, and bow more."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.spread), design, "Uneven heat", "How much the heat differed between bricks of this lot."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.reduction), design, "Starved of air", "Share of the firing without air, which turns red clay brown to black."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.clay), design, "Clay", "Clay the lot is made of."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.second), design, "Mixed with", "Second clay kneaded into it."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.mixture), design, "Of the second clay", "Share of that second clay."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.streak), design, "Streaks", "Distance between streaks of the two clays, 0 where they were mixed even."),
                Named(fired.Control(lot, static (ref material_fired_lot held) => ref held.size), design, "Size varies", "How much the bricks differ in length and height."))
            .Somes().Map(static Row<StudioState> (field) => field.Under(StudioState.Designed)).Strict();

    private static Option<Field<MaterialDesign>> Named<T>(MaterialControl<T> control, MaterialDesign design, string name, string help) where T : notnull
        => control.Field(design).Map(field => field with { Name = name, Help = help });

    // --- [CLAYS]

    private Command<StudioState>.Choose<MaterialPreset> Clay(MaterialRows fired, MaterialRows clays)
        => Row.Choose<StudioState, MaterialPreset>("Add a clay",
            _ => MaterialListing.Current.Record(nameof(material_clay)).ToSeq().Bind(static record => record.Presets)
                .Filter(preset => !Names.Exists(name => string.Equals(name.Entry, preset.Title, StringComparison.OrdinalIgnoreCase))),
            (state, clay) => Added(state, clay, fired, clays)) with {
            Face = static (_, preset) => new Item<MaterialPreset>(preset.Title) { Section = preset.Family, Terms = preset.Synonyms, Note = preset.Source },
            Help = "The new lot starts at a tenth of the mix.",
        };

    private Fin<StudioState> Added(StudioState state, MaterialPreset clay, MaterialRows fired, MaterialRows clays)
        => from held in Read(state).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step))
           from shares in held.Added(Started)
           from made in clays.Place
           from burned in fired.Place
           from next in Edited(state, clays.Add(clay.Title, new material_clay()) + MaterialEdit.Preset($"{made}.{clay.Title}", clay.Name)
               + fired.Add(clay.Title, new material_fired_lot()) + MaterialEdit.Choose($"{burned}.{clay.Title}.{nameof(material_fired_lot.clay)}", clay.Title)
               + Lots.Add(clay.Title, new material_lot { gathered = Sorted(state) ? 1f / Packs(state).Open : 0f }) + Lots.Weigh(shares))
           select next;

    // --- [ORDER]

    private MaterialControl<float> Gathered(int index) => Lots.Control(Names[index].Entry, static (ref material_lot lot) => ref lot.gathered);

    private bool Sorted(StudioState state) => state.Finish.Exists(finish => Pack.Origin(finish.Design) == Some(MaterialOrigin.Author));

    private double PerSquareMeter(MaterialDesign design) => new UnitLayout(design, Units).Numbers switch { var (length, height, beside, above) => 1d / ((length + beside) * (height + above)) };

    private PackOrder Packs(StudioState state)
        => (from finish in state.Finish.Filter(_ => Sorted(state))
            from pack in Pack.In(finish.Design)
            from shared in Names.Map((_, index) => Gathered(index).In(finish.Design)).Somes().Map(static held => held.Value).Find(static share => share > 0f)
            let open = int.Max(1, (int)float.Round(1f / shared))
            select state.Bench.Packs with { Open = open, Size = int.Max(1, (int)double.Round((double)pack.Value.X * pack.Value.Y * PerSquareMeter(finish.Design) / open)) }).IfNone(state.Bench.Packs);

    private Fin<StudioState> Laid(StudioState state, PackOrder order, bool sorted) {
        (UnitsNet.Length along, UnitsNet.Length up) = state.Finish.Map(finish => order.Reach(PerSquareMeter(finish.Design))).IfNone((UnitsNet.Length.Zero, UnitsNet.Length.Zero));
        return Edited(state with { Bench = state.Bench with { Packs = order } }, Names.Map((_, index) => sorted ? Gathered(index).Set(1f / order.Open) : Gathered(index).Reset())
            .Fold(sorted ? Pack.Set(new Vector2((float)along.Meters.ToDouble(), (float)up.Meters.ToDouble())) : Pack.Reset(), static (held, edit) => held + edit));
    }

    private static Seq<(Option<string> Lot, int Count)> Counts(StudioState state) => state.Bench.Order.ToSeq().Bind(static held => held.Lots);

    private static int Count(StudioState state) => Counts(state).Sum(static lot => lot.Count);

    private Fin<(Seq<int> Packs, Shares Mix, int Spare)> Bought(StudioState state)
        => Read(state).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step)).Bind(shares => Packs(state).Sorted(shares, Count(state)));

    private string Told(StudioState state)
        => (state.Bench.Order.Bind(static held => held.Orders.Match(Succ: static _ => Option<string>.None, Fail: static error => Some(error.Message))), Count(state)) switch {
            ( { IsSome: true } refusal, _) => refusal.IfNone(""),
            (_, 0) => "Select flat walls to see what to buy for them.",
            (_, var count) => string.Create(LocalText.Culture, $"{count:N0} for the selected walls: {string.Join(", ", Counts(state).Map(static lot => string.Create(LocalText.Culture, $"{lot.Count:N0} {lot.Lot.IfNone("of no lot")}")))}."),
        };

    private string Packed(StudioState state) {
        PackOrder order = Packs(state);
        return Sorted(state)
            ? Bought(state).Match(
                Succ: bought => string.Create(LocalText.Culture, $"{bought.Packs.Sum(identity):N0} packs of {order.Size:N0}: {Listed(bought.Packs)}. {bought.Spare:N0} left over."),
                Fail: static error => error.Message)
            : order.Blended(Count(state)) switch { var (packs, spare) => string.Create(LocalText.Culture, $"{packs:N0} packs of {order.Size:N0}, the same mix in each. {spare:N0} left over.") };

        string Listed(Seq<int> packs) => string.Join(", ", Names.Zip(packs).Filter(static row => row.Second > 0).Map(static row => string.Create(LocalText.Culture, $"{row.Second:N0} {row.First.Entry}")));
    }

    private Group<StudioState> Order => new(
        Row.Show<StudioState>("Count", state => new View.Text(Told(state)) { Role = TypeRole.Note }),
        Row.Of<StudioState, bool>("Packs of one lot", state => Some(Sorted(state)), (state, sorted) => Laid(state, Packs(state), sorted), key: Some(KeyOf(nameof(material_units.gathering)))) with {
            Help = "On, each pack holds one lot, and lots come out in patches unless many packs stand open. Off, the maker blended the mix into every pack. Patches show on walls with maps of their own, which Lay Again and Form on These Walls give them.",
        },
        Row.Of<StudioState, int>("Packs open at once", state => Some(Packs(state).Open), (state, open) => Laid(state, Packs(state) with { Open = open }, sorted: true),
            static _ => new Domain<int>.Measured(Scale.Count.Above(0d)), Some(KeyOf(nameof(PackOrder.Open)))) with {
            Shown = Sorted,
            Help = "How many the bricklayer takes bricks from at a time. With a pack of every lot open for the whole wall, no patches are left.",
        },
        Row.Of<StudioState, int>("In a pack", state => Some(Packs(state).Size), (state, size) => Sorted(state) ? Laid(state, Packs(state) with { Size = size }, sorted: true)
                : state with { Bench = state.Bench with { Packs = state.Bench.Packs with { Size = size } } },
            static _ => new Domain<int>.Measured(Scale.Count.Above(0d)), Some(KeyOf(nameof(PackOrder.Size)))) with {
            Help = "Packs of facing bricks hold about 370 to 520. Ask the maker.",
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Packs.Breakage) with { Domain = static _ => new Domain<double>.Measured(Scale.Percent.Below(0.5d)) }) with { Name = "For breakage" },
        Row.Show<StudioState>("Packs", state => new View.Text(Packed(state)) { Role = TypeRole.Note }) with { Shown = static state => Count(state) > 0 },
        Row.Change<StudioState>("Round to Whole Packs", state => Bought(state).Bind(bought => Edited(state, Lots.Weigh(bought.Mix)))) with {
            Shown = state => Count(state) > 0 && Sorted(state),
            Help = "Moves the shares to those of the packs. Every lot keeps at least one.",
        }) {
        Name = "To buy",
        Folded = true,
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MixEditor {
    internal static Group<StudioState> Mix { get; } = new() {
        Name = nameof(Mix),
        Shown = static state => state.Finish.Exists(static finish => !Blend.Of(finish.Design).IsEmpty),
        Content = static (snapshot, _) => (from state in snapshot.Targets.Head
                                           from finish in state.Finish
                                           select (State: state, finish.Design)).ToSeq().Bind(static row => Blend.Of(row.Design).Bind(blend => blend.Rows(row.State, row.Design))),
    };

    // --- [READING]

    internal static Widget Model(WidgetState<StudioState> state)
        => state.Held || !state.Session.Exists(static session => !session.Hidden && session.Panel != PanelState.Closed && session.Tool == StudioTools.Edit) ? Widget.Empty
            : (from finish in state.Value.Finish
               let blends = Blend.Of(finish.Design)
               where !blends.IsEmpty
               select Colored(state.Value, finish, blends) + Ordered(state.Value, finish)).IfNone(Widget.Empty);

    private static Widget Colored(StudioState state, MaterialFinish finish, Seq<Blend> blends)
        => blends.FoldM(finish.Design, static (design, blend) => blend.Alone(design)).As().ToOption()
            .Filter(even => DesignMaterial.Forming.IsSucc && state.Bench.Colors.ForAll(held => held.Design != even)).Map(even => Widget.Deferred(even,
                (+(blends.MapM(blend => blend.Colored(state.Document, finish)).Map(static rows => toHashMap(rows.Flatten())) | @catch(static error => !error.IsCancellation, static _ => IO.pure(HashMap<Key, Unicolour>()))))
                    .Bind(colors => state.Bring(bench => bench with { Colors = Some(new LotColors(even, colors)) })).Map(static _ => Widget.Empty), requiredForPresentation: false)).IfNone(Widget.Empty);

    private static Widget Ordered(StudioState state, MaterialFinish finish) {
        OrderedWalls walls = OrderedWalls.Of(state, finish);
        return state.Bench.Order.Exists(held => held.Of == walls) ? Widget.Empty : Widget.Deferred(walls,
            (+(Placement.Ordered(state).Map(static orders => Fin.Succ(orders)) | @catch(static error => !error.IsCancellation, static error => IO.pure(Fin.Fail<Seq<MaterialOrder>>(error)))))
                .Bind(orders => state.Bring(bench => bench with { Order = Some(new WallOrder(walls, orders)) })).Map(static _ => Widget.Empty), requiredForPresentation: false);
    }
}
