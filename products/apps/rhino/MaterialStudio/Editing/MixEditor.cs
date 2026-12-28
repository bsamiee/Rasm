using System.Globalization;
using System.Numerics;
using MaterialStudio.Library;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LotColors(MaterialDesign Design, HashMap<Key, Unicolour> Colors);

internal sealed record SelectedWalls(
    MaterialFinish Finish, Seq<(SurfaceTarget Target, bool IsFormed, (uint Shape, Seq<UInt128> Lying) Revision)> Surfaces, Seq<MaterialOverrides> Stated, Option<(double Along, double Up, double Return)> Start) {
    internal static SelectedWalls Of(StudioState state, MaterialFinish finish)
        => new(finish, state.Selected.Map(static row => (row.Target, row.IsFormed, row.Revision)).Strict(), state.Laid.Map(static wall => wall.Overrides).Strict(),
            state.Bench.SettingOut.Map(static held => (held.Along, held.Up, held.Return)));
}

internal sealed record WallOrder(SelectedWalls Of, Fin<(Seq<MaterialOrder> Orders, int Left)> Found) {
    internal Seq<(string Name, int Count)> Specials => LaidRun.Specials(Found.Map(static found => found.Orders).IfFail([]));

    internal Seq<(Option<string> Lot, int Count)> Lots
        => toSeq(Found.Map(static found => found.Orders).IfFail([]).Bind(static order => order.Bought).Filter(static bought => bought.Kind.IsNone).GroupBy(static bought => bought.Lot.Bind(static lot => lot.Name))
            .Select(static lot => (lot.Key, lot.Sum(static bought => bought.Count)))).Strict();
}

internal sealed record PackOrder {
    public int Size { get; init; } = 500;
    public int Open { get; init; } = 3;
    public double Breakage { get; init; } = 0.05;
    public UnitsNet.Length Lift { get; init; } = UnitsNet.Length.FromMeters(1.5);

    private int Needed(int units) => units + (int)double.Ceiling(units * Breakage);

    internal (int Packs, int Spare) Blended(int units) {
        int packs = (int)double.Ceiling((double)Needed(units) / Size);
        return (packs, packs * Size - Needed(units));
    }

    internal Fin<(Seq<int> Packs, Shares Mix, int Spare)> Sorted(Shares mix, int units)
        => from packs in mix.Apportioned(int.Max(mix.Rows.Filter(static row => row.Part > 0d).Count, Blended(units).Packs))
           from bought in Shares.Of(packs.Map(static count => (double)count).Strict())
           select (packs, bought, packs.Sum(identity) * Size - Needed(units));

    internal (UnitsNet.Length Along, UnitsNet.Length Up) Reach(double perSquareMeter) {
        double area = Size * Open / perSquareMeter;
        double up = double.Min(double.Sqrt(area), Lift.Meters.ToDouble());
        return (UnitsNet.Length.FromMeters(area / up), UnitsNet.Length.FromMeters(up));
    }
}

internal sealed record Blend(MaterialControl<material_units> Units, Option<(MaterialRows Lots, MaterialRows Clays)> Kiln, Seq<(string Entry, string Title)> Names) {
    private const double Started = 0.1;
    private const int Texels = 128;
    private const int Fittings = 3;
    private const string Unread = "nothing says how the bond runs over it";

    private static readonly MaterialMember<material_clay, Vector3> s_tone = static (ref material_clay clay) => ref clay.body.matrix.body.color;

    internal MaterialRows Lots { get; } = Units.Rows(static (ref material_units units) => ref units.lots);
    private MaterialControl<Vector2> Pack { get; } = Units.Control(static (ref material_units units) => ref units.gathering.pack);
    private MaterialControl<uint> Open { get; } = Units.Control(static (ref material_units units) => ref units.gathering.open);

    internal static Func<MaterialDesign, Seq<Blend>> Of { get; } = memo<MaterialDesign, Seq<Blend>>(static design =>
        design.Controls<material_units>()
            .Map(units => new Blend(units, Fired(design, units.Step), units.Rows(static (ref material_units held) => ref held.lots).In<material_lot>(design).Map(static (lot, index) => lot.Name.Map(static name => (name, LocalText.Culture.TextInfo.ToTitleCase(name)))
                .IfNone(() => (string.Create(CultureInfo.InvariantCulture, $"[{index}]"), LocalText.Write("Lot {number, number}", ("number", index + 1))))).Strict()))
            .Filter(static blend => !blend.Names.IsEmpty).Strict());

    private static Option<(MaterialRows Lots, MaterialRows Clays)> Fired(MaterialDesign design, string step)
        => Some(design.Control<material_fired_clay>(step)).Filter(fired => fired.Read(design).IsSome).Map(static fired =>
            (fired.Rows(static (ref material_fired_clay clay) => ref clay.kiln.lots), fired.Rows(static (ref material_fired_clay clay) => ref clay.clays)));

    private Key Home => new Key.Named(Lots.Place.IfFail(Lots.Step));

    private Key KeyOf(string row) => new Key.Named(row).Under(Home);

    private Key KeyOf(int index) => KeyOf(Names[index].Entry);

    // --- [SHARES]

    internal Option<Shares> Read(StudioState state) => Locked(state, Lots.Weights.Read);

    private Option<Shares> Locked(StudioState state, Func<MaterialDesign, Option<Shares>> read)
        => from finish in state.Finish
           from shares in read(finish.Design)
           select toSeq(Range(0, int.Min(Names.Count, shares.Rows.Count))).Filter(index => state.Bench.Locked.Contains(KeyOf(index)))
               .Fold(shares, static (held, index) => held.Holding(index, held: true).IfFail(held));

    private Fin<StudioState> Weighed(StudioState state, Shares shares)
        => StudioState.Designed.Changed(state, design => Lots.Weights.Written(design, shares)).Map(next => next.With(bench => bench with {
            Locked = Names.Zip(shares.Rows).Map((row, index) => (Key: KeyOf(index), row.Second.Held))
                .Fold(bench.Locked, static (locked, row) => row.Held ? locked.TryAdd(row.Key) : locked.Remove(row.Key)),
        }));

    private Fin<StudioState> Changed(StudioState state, Func<Shares, Fin<Shares>> change)
        => Read(state).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step)).Bind(change).Bind(shares => Weighed(state, shares));

    internal static Option<Seq<LayoutLot>> Mixed(MaterialDesign design)
        => design.Controls<material_units>().Count is 1 && Of(design) is [var blend] && blend.Units.Rows(static (ref material_units units) => ref units.bond.kinds).In<material_unit_kind>(design).ForAll(static kind => kind.Row.lots.count is 0u)
            ? Some(blend.Lots.In<material_lot>(design)).Filter(static lots => lots.Count > 1 && lots.ForAll(static lot => lot.Row.name > 0u))
                .Map(static lots => lots.Map(static lot => new LayoutLot(new LayoutEntry(lot.Row.name, lot.Name), lot.Row.share) { Gathered = lot.Row.gathered }).Strict())
            : None;

    // --- [COLORS]

    internal Option<Unicolour> Colored(StudioState state, string lot)
        => Names.Map(static (name, index) => (name.Entry, Index: index)).Find(row => string.Equals(row.Entry, lot, StringComparison.Ordinal))
            .Bind(row => state.Bench.Colors.Bind(held => held.Colors.Find(KeyOf(row.Index))));

    internal Fin<MaterialDesign> Alone(MaterialDesign design, Option<int> lot = default)
        => Shares.Of(Names.Map((_, index) => lot.ForAll(held => held == index) ? 1d : 0d).Strict()).Bind(shares => design.Edit(Lots.Weigh(shares)));

    internal IO<Seq<(Key Lot, Unicolour Color)>> Colored(RhinoDoc doc, MaterialFinish finish)
        => Names.Map((_, index) => index).MapM(index =>
                from alone in IO.lift(Alone(finish.Design, Some(index)))
                from maps in (finish with { Design = alone }).Maps(Texels, [MaterialProperty.Base, MaterialProperty.EdgeDistance], Some(doc))
                from color in IO.lift(() => Mean(maps)).OffMainThread
                select color.Map(held => (KeyOf(index), held)))
            .Map(static rows => rows.Somes().Strict());

    private static Option<Unicolour> Mean(MaterialMaps maps)
        => (maps.Plane(MaterialProperty.Base), maps.Plane(MaterialProperty.EdgeDistance)).Apply(static (colors, edges) => Enumerable.Range(0, Texels * Texels)
                .Where(index => edges[index].X < 0f).Aggregate(Vector4.Zero, (sum, index) => sum + new Vector4(colors[index].AsVector3() * colors[index].W, 1f))).As()
            .Filter(static sum => sum.W > 0f).Map(static sum => new Unicolour(ColourSpace.RgbLinear, sum.X / sum.W, sum.Y / sum.W, sum.Z / sum.W));

    // --- [ROWS]

    internal Seq<Row<StudioState>> Rows(StudioState state, MaterialDesign design)
        => [Bar(state), .. Names.Map((_, index) => Lot(state, index, design)), .. Kiln.ToSeq().Bind(kiln => Clay(kiln.Lots, kiln.Clays).Cons(Clays)), Order];

    private Field<StudioState, Shares> Bar(StudioState state) {
        HashMap<Key, Unicolour> colors = state.Bench.Colors.Map(static held => held.Colors).IfNone([]);
        return Row.Of(new Property<StudioState, Shares>(Home, "Shares", Read) {
            Write = Some<Func<StudioState, Shares, Fin<StudioState>>>(Weighed),
            Default = Some<Func<StudioState, Option<Shares>>>(now => Lots.Weights.Default.Bind(standard => Locked(now, standard))),
        }).Drawn(bound => new ShareEditor(bound) {
            Lists = false,
            Face = index => new TrackSegment(KeyOf(index), Names[index].Title, 0f) { Color = colors.Find(KeyOf(index)).Map<ColorValue>(static color => new ColorValue.Fixed(color)) },
        }).Styled(row: Some<Func<FieldRow, FieldRow>>(static row => row with { Placement = LabelPlacement.Within })) with {
            Help = "Drag a boundary to trade one lot for its neighbor.",
        };
    }

    private Field<StudioState, double> Lot(StudioState now, int index, MaterialDesign design) {
        (string entry, string title) = Names[index];
        bool lit = (now.Bench.Laying.Lots + now.Bench.Picked.Bind(static held => held.Seen).Bind(static seen => seen.Unit.Lot).Bind(static lot => lot.Name).ToSeq())
            .Exists(lot => string.Equals(lot, entry, StringComparison.Ordinal));
        Seq<View> counted = Counts(now).Find(lot => lot.Lot == Some(entry)).Map<View>(static lot => new View.Text(LocalText.Culture.Figure(lot.Count)) { Role = TypeRole.Value }).ToSeq();
        return Row.Of<StudioState, double>(title, state => Read(state).Bind(shares => shares.Rows.At(index)).Map(static row => row.Part),
            (state, part) => Changed(state, shares => shares.With(index, part)),
            state => new Domain<double>.Measured(Scale.Percent.Below(1d - Read(state).Map(shares => shares.Rows.Map((row, at) => at != index && row.Held ? row.Part : 0d).Sum(identity)).IfNone(0d))),
            Some(KeyOf(index))).Styled(row: Some<Func<FieldRow, FieldRow>>(row => row with {
                LabelRole = lit ? TypeRole.Heading : row.LabelRole,
                Tools = [.. lit ? Seq<View>(new View.Text("This brick") { Role = TypeRole.Label, Style = StyleRole.Chip }) : [], .. counted, .. row.Tools],
            })) with {
            Help = "Share of the bricks delivered, and how many the selected walls take. The others give way in proportion. Click a brick on the wall to see its lot here.",
            Folded = Some(new Group<StudioState>([
                Row.Of<StudioState, bool>("Keep this share", state => Read(state).Bind(shares => shares.Rows.At(index)).Map(static row => row.Held),
                    (state, held) => Changed(state, shares => shares.Holding(index, held)), key: Some(new Key.Named(nameof(Share.Held)).Under(KeyOf(index)))),
                .. Kiln.ToSeq().Bind(kiln => kiln.Lots.Row<material_fired_lot>(Names[index].Entry).Fields(design, now.Measured.Measures)).Map(static row => row.Under(StudioState.Designed)),
                Row.Change<StudioState>("Take Out of the Mix", state => Removed(state, index)) with {
                    Key = Some(new Key.Named(nameof(Removed)).Under(KeyOf(index))),
                    Shown = _ => Names.Count > 1,
                },
            ])),
        };
    }

    private Fin<StudioState> Removed(StudioState state, int index)
        => from held in Read(state).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step))
           from shares in held.Without(index)
           from next in StudioState.Designed.Changed(state, design => design.Edit(Kiln.Map(kiln => Taken(design, kiln.Lots, Names[index].Entry)).IfNone(() => Lots.Row<material_lot>(Names[index].Entry).Reset()) + Lots.Weigh(shares)))
           select next.With(bench => bench with { Locked = bench.Locked.Remove(KeyOf(index)) });

    // --- [CLAYS]

    private Command<StudioState>.Choose<MaterialPreset> Clay(MaterialRows fired, MaterialRows clays)
        => Row.Choose<StudioState, MaterialPreset>("Add a clay", _ => clays.Presets, (state, clay) => Added(state, clay, fired, clays)) with {
            Face = static (_, preset) => new Item<MaterialPreset>(preset.Title) { Section = preset.Family, Terms = preset.Synonyms, Note = preset.Source },
            Help = "The new lot starts at a tenth of the mix. Add a clay again for another firing of it, and give that lot its own heat.",
        };

    private Fin<StudioState> Added(StudioState state, MaterialPreset clay, MaterialRows fired, MaterialRows clays)
        => from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
           from held in Read(state).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step))
           from shares in held.Added(Started)
           let named = clays.In<material_clay>(finish.Design).Choose(static row => row.Name).Strict()
           let dug = named.Find(name => clays.Row<material_clay>(name).Base(finish.Design) == Some(clay))
           let earth = dug.IfNone(() => MaterialDesign.Unused(clay.Title, Among(named)))
           let lot = MaterialDesign.Unused(clay.Title, Among(Names.Map(static name => name.Entry) + fired.In<material_fired_lot>(finish.Design).Choose(static row => row.Name)))
           from next in StudioState.Designed.Changed(state, design => design.Edit((dug.IsSome ? MaterialEdit.Empty : clays.Add(earth, clay))
               + fired.Add(lot, new material_fired_lot()) + fired.Row<material_fired_lot>(lot).Control(static (ref material_fired_lot made) => ref made.clay).Set(earth)
               + Lots.Add(lot, new material_lot { gathered = Sorted(state) ? 1f : 0f }) + Lots.Weigh(shares)))
           select next;

    // --- [MATCHING]

    private Seq<Row<StudioState>> Clays => [
        Row.Run<StudioState>("Clay From a Color…", state => StockDialog.Color("Color of the Brick", state.Document).Bind(color => Matched(state, color))) with {
            Key = Some(KeyOf(nameof(Unicolour))),
            Help = "Adds a lot of the nearest clay, fired to this color.",
        },
        Row.Run<StudioState>("Clay From the Model", state => Placement.Sampled(state, "Click a surface with the color you want", material =>
            MaterialTile.Of(MaterialEntry.Of(material)).Look(state.Document).Bind(look => IO.lift(look.Palette.Colors.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(Palette))))).Bind(color => Matched(state, color.Color)))) with {
            Key = Some(KeyOf(nameof(MaterialTile))),
            Help = "Adds a lot in the color a surface shows most of.",
        },
        Row.Run<StudioState>("Lots From a Photo…", state => PhotoLots.Ask(state, this)) with {
            Key = Some(KeyOf(nameof(PhotoLots))),
            Help = "Reads the lots and their shares from the photo open in Find. Without one, choose it, mark the wall in it and press Mix From This Photo.",
        },
    ];

    internal double Joints(StudioState state)
        => state.Finish.Bind(finish => UnitLayout.Of(finish.Design).Last).Map(static layout => layout.Numbers switch {
            var (length, height, beside, above) => 1d - length * height / ((length + beside) * (height + above)),
        }).IfNone(1d);

    private IO<Unit> Matched(StudioState state, Unicolour color)
        => Matched(state, "Add a Clay", [(color, 1d)], alone: false);

    internal IO<Unit> Matched(StudioState state, string label, Seq<(Unicolour Color, double Share)> wanted, bool alone)
        => from now in StudioState.Read(state.Document)
           from same in IO.lift(Fault.Unless(now.Identity == state.Identity, RhinoReason.Missing, state.Title))
           from finish in IO.lift(now.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))))
           from kiln in IO.lift(Kiln.ToFin(Fault.Of(RhinoReason.Missing, nameof(material_clay))))
           from shares in IO.lift(alone ? Shares.Of(wanted.Map(static lot => lot.Share).Strict()) : Read(now).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step)).Bind(static held => held.Added(Started)))
           from start in IO.lift(Lotted(finish.Design, kiln, wanted.Map(static lot => lot.Color).Strict(), shares, alone))
           from fitted in DesignMaterial.Forming.Match(
               Succ: _ => toSeq(Range(0, Fittings)).FoldM(start.Design, (design, _) => Fitted(state.Document, finish with { Design = design }, kiln.Clays, start.Made)),
               Fail: _ => IO.pure(start.Design)).As()
           from written in StudioState.Source(state.Document).Write(new Commit<StudioState>(label, held => StudioState.Designed.Written(held, fitted)
               .Map(next => alone ? next.With(static bench => bench with { Locked = [] }) : next)) { Selection = Some(HashSet(state.Identity)) })
           select written;

    private Fin<(MaterialDesign Design, Seq<(string Lot, string Clay, Unicolour Color)> Made)> Lotted(
        MaterialDesign design, (MaterialRows Lots, MaterialRows Clays) kiln, Seq<Unicolour> colors, Shares shares, bool alone)
        => from made in colors.FoldM((Design: design, Made: Seq<(string Lot, string Clay, Unicolour Color)>()), (held, color) =>
               from near in toSeq(kiln.Clays.Presets.Choose(preset => preset.Read(s_tone).Map(tone => (Preset: preset, Away: Toned(tone).Difference(color, DeltaE.Ok))))
                   .OrderBy(static row => row.Away)).Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(material_clay)))
               let clay = MaterialDesign.Unused(near.Preset.Title, Among(kiln.Clays.In<material_clay>(held.Design).Choose(static row => row.Name).Strict()))
               let lot = MaterialDesign.Unused(near.Preset.Title, Among((Lots.In<material_lot>(held.Design).Choose(static row => row.Name) + kiln.Lots.In<material_fired_lot>(held.Design).Choose(static row => row.Name)).Strict()))
               from next in held.Design.Edit(kiln.Clays.Add(clay, near.Preset) + kiln.Clays.Row<material_clay>(clay).Control(s_tone).Set(Gamut.StandardRgb.Linear(color).AsVector3())
                   + kiln.Lots.Add(lot, new material_fired_lot()) + kiln.Lots.Row<material_fired_lot>(lot).Control(static (ref material_fired_lot fired) => ref fired.clay).Set(clay)
                   + Lots.Add(lot, new material_lot { gathered = Sorted(design) ? 1f : 0f }))
               select (Design: next, Made: held.Made.Add((lot, clay, color)))).As()
           from whole in made.Design.Edit((alone ? Names.Map(name => name.Entry).Map(name => Taken(design, kiln.Lots, name)) : []).Fold(MaterialEdit.Empty, static (held, edit) => held + edit) + Lots.Weigh(shares))
           select (whole, made.Made);

    private MaterialEdit Taken(MaterialDesign design, MaterialRows fired, string lot)
        => Lots.Row<material_lot>(lot).Reset() + Some(fired.Row<material_fired_lot>(lot)).Filter(held => held.Read(design).IsSome).Map(static held => held.Reset()).IfNone(MaterialEdit.Empty);

    private IO<MaterialDesign> Fitted(RhinoDoc doc, MaterialFinish finish, MaterialRows clays, Seq<(string Lot, string Clay, Unicolour Color)> made)
        => from blend in IO.lift(Of(finish.Design).Find(held => string.Equals(held.Units.Step, Units.Step, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Missing, Units.Step)))
           from seen in blend.Colored(doc, finish)
           from fitted in IO.lift(made.FoldM(finish.Design, (design, lot) =>
               (from shown in seen.Find(row => row.Lot == KeyOf(lot.Lot))
                let tone = clays.Row<material_clay>(lot.Clay).Control(s_tone)
                from held in tone.Read(design)
                select design.Edit(tone.Set(Vector3.Clamp(held * Gamut.StandardRgb.Linear(lot.Color).AsVector3() / Vector3.Max(Gamut.StandardRgb.Linear(shown.Color).AsVector3(), new Vector3(1e-3f)), new Vector3(1e-3f), Vector3.One))))
                   .IfNone(design)).As())
           select fitted;

    private static Unicolour Toned(Vector3 tone) => new(ColourSpace.RgbLinear, tone.X, tone.Y, tone.Z);

    private static Func<string, bool> Among(Seq<string> taken) => name => taken.Exists(held => string.Equals(held, name, StringComparison.OrdinalIgnoreCase));

    // --- [PACKS]

    private MaterialControl<float> Gathered(int index) => Lots.Row<material_lot>(Names[index].Entry).Control(static (ref material_lot lot) => ref lot.gathered);

    private bool Sorted(MaterialDesign design) => Pack.Origin(design) == Some(MaterialOrigin.Author);

    private bool Sorted(StudioState state) => state.Finish.Exists(finish => Sorted(finish.Design));

    private Option<double> PerSquareMeter(MaterialDesign design)
        => (UnitLayout.Of(design).Find(layout => layout.Units.Property.Key == Units.Property.Key) || UnitLayout.Of(design).Last)
            .Map(static layout => layout.Numbers switch { var (length, height, beside, above) => 1d / ((length + beside) * (height + above)) });

    private PackOrder Packs(StudioState state) => state.Finish.Map(finish => Packs(finish.Design, state.Bench.Packs)).IfNone(state.Bench.Packs);

    private PackOrder Packs(MaterialDesign design, PackOrder usual)
        => (from pack in Pack.Read(design).Filter(_ => Sorted(design))
            from held in Open.Read(design)
            from laid in PerSquareMeter(design)
            let open = int.Max(1, (int)held)
            select usual with { Open = open, Size = int.Max(1, (int)double.Round((double)pack.X * pack.Y * laid / open, MidpointRounding.ToEven)) }).IfNone(usual);

    private MaterialEdit Packed(MaterialDesign design, PackOrder order)
        => PerSquareMeter(design).Map(order.Reach).Map(reach => Pack.Set(new Vector2((float)reach.Along.Meters.ToDouble(), (float)reach.Up.Meters.ToDouble())) + Open.Set((uint)order.Open)).IfNone(MaterialEdit.Empty);

    internal static Fin<MaterialDesign> Refilled(MaterialDesign design, MaterialDesign resized)
        => Of(design).Filter(blend => blend.Sorted(design)).FoldM(resized, (held, blend) => held.Edit(blend.Packed(held, blend.Packs(design, new PackOrder())))).As();

    private Fin<StudioState> Laid(StudioState state, PackOrder order, bool sorted)
        => StudioState.Designed.Changed(state.With(bench => bench with { Packs = order }), design => design.Edit(Names.Map((_, index) => sorted ? Gathered(index).Set(1f) : Gathered(index).Reset())
            .Fold(sorted ? Packed(design, order) : Pack.Reset() + Open.Reset(), static (held, edit) => held + edit)));

    // --- [ORDER]

    private static Seq<(Option<string> Lot, int Count)> Counts(StudioState state) => state.Bench.Order.ToSeq().Bind(static held => held.Lots);

    private static int Count(StudioState state) => Counts(state).Sum(static lot => lot.Count);

    private Fin<(Seq<int> Packs, Shares Mix, int Spare)> Bought(StudioState state)
        => Read(state).ToFin(Fault.Of(RhinoReason.Missing, Lots.Step)).Bind(shares => Packs(state).Sorted(shares, Count(state)));

    private static string Told(StudioState state)
        => state.Bench.Order.Bind(static held => held.Found.Match(Succ: static _ => Option<string>.None, Fail: static error => error.Message))
            .IfNone(() => (Count(state), state.Bench.Order.Map(static held => held.Specials).IfNone([]), state.Bench.Order.Bind(static held => held.Found.ToOption()).Map(static found => found.Left).IfNone(0)) switch {
                (0, [], 0) => "Select walls to see what to buy for them.",
                (0, [], var left) => LaidSurface.Told(left, Unread).TrimStart(),
                (0, var specials, var left) => LocalText.Write("Specials alone for the selected walls, bought by the piece: {kinds}.", ("kinds", Listed(specials))) + LaidSurface.Told(left, Unread),
                var (count, specials, left) => LocalText.Write("{count, number} for the selected walls: {lots}.",
                        ("count", count), ("lots", Listed(Counts(state).Map(static lot => (lot.Lot.IfNone("of no lot"), lot.Count)))))
                    + (specials.IsEmpty ? "" : LocalText.Write(" Specials, bought by the piece: {kinds}.", ("kinds", Listed(specials)))) + LaidSurface.Told(left, Unread),
            });

    private string Packed(StudioState state) {
        PackOrder order = Packs(state);
        return Sorted(state)
            ? Bought(state).Match(
                Succ: bought => LocalText.Write("{packs, number} packs of {size, number}: {lots}. {spare, number} left over.",
                    ("packs", bought.Packs.Sum(identity)), ("size", order.Size), ("lots", Listed(Names.Zip(bought.Packs).Map(static row => (row.First.Title, row.Second)))), ("spare", bought.Spare)),
                Fail: static error => error.Message)
            : order.Blended(Count(state)) switch {
                var (packs, spare) => LocalText.Write("{packs, number} packs of {size, number}, the same mix in each. {spare, number} left over.", ("packs", packs), ("size", order.Size), ("spare", spare)),
            };
    }

    private static string Listed(Seq<(string Name, int Count)> lots)
        => string.Join(", ", lots.Filter(static lot => lot.Count > 0).Map(static lot => LocalText.Write("{count, number} {name}", ("count", lot.Count), ("name", lot.Name))));

    private Group<StudioState> Order => new(
        StudioTools.Note("Count", static state => Told(state)),
        Row.Of<StudioState, bool>("Packs of one lot", state => Some(Sorted(state)), (state, sorted) => Laid(state, Packs(state), sorted), key: Some(KeyOf(nameof(material_units.gathering)))) with {
            Help = "On, each pack holds one lot, and lots come out in patches, fainter the more packs stand open. Off, the maker blended the mix into every pack. Patches show on walls with maps of their own, which Lay Again and Form on These Walls give them.",
        },
        Row.Of<StudioState, int>("Packs open at once", state => Some(Packs(state).Open), (state, open) => Laid(state, Packs(state) with { Open = open }, sorted: true),
            state => new Domain<int>.Measured(state.Finish.Bind(finish => Open.Field(finish.Design).Bind(field => field.Property.Measure(finish.Design))).IfNone(Scale.Count).Above(1d)), Some(KeyOf(nameof(PackOrder.Open)))) with {
            Shown = Sorted,
            Help = "How many the bricklayer takes bricks from at a time. More of them make larger, fainter patches.",
        },
        Row.Of<StudioState, int>("In a pack", state => Some(Packs(state).Size), (state, size) => Sorted(state) ? Laid(state, Packs(state) with { Size = size }, sorted: true)
                : state.With(bench => bench with { Packs = bench.Packs with { Size = size } }),
            static _ => new Domain<int>.Measured(Scale.Count.Above(1d)), Some(KeyOf(nameof(PackOrder.Size)))) with {
            Help = "Packs of facing bricks hold about 370 to 520. Ask the maker.",
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Packs.Breakage) with { Domain = static _ => new Domain<double>.Measured(Scale.Percent.Below(0.5d)) }) with { Name = "For breakage" },
        StudioTools.Note("Packs", state => Count(state) > 0 ? Some(Packed(state)) : None),
        Row.Change<StudioState>("Round to Whole Packs", state => Bought(state).Bind(bought => StudioState.Designed.Changed(state, design => Lots.Weights.Written(design, bought.Mix)))) with {
            Shown = state => Count(state) > 0 && Sorted(state),
            Help = "Moves the shares to those of the packs. Every lot keeps at least one.",
        }) {
        Name = "To buy",
        Folded = true,
        Shown = state => state.Finish.Exists(finish => PerSquareMeter(finish.Design).IsSome),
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
        => state.Held || !state.Session.Shows(StudioTools.Edit) ? Widget.Empty
            : (from finish in state.Value.Finish
               let blends = Blend.Of(finish.Design)
               where !blends.IsEmpty
               select Colored(state.Value, finish, blends) + Ordered(state.Value, finish)).IfNone(Widget.Empty);

    private static Widget Colored(StudioState state, MaterialFinish finish, Seq<Blend> blends)
        => blends.FoldM(finish.Design, static (design, blend) => blend.Alone(design)).As().ToOption()
            .Filter(even => DesignMaterial.Forming.IsSucc && state.Bench.Colors.ForAll(held => held.Design != even)).Map(even => state.Brought(even,
                blends.MapM(blend => blend.Colored(state.Document, finish)).Map(static rows => toHashMap(rows.Flatten())) | @catch(static error => !error.IsCancellation, static _ => IO.pure(HashMap<Key, Unicolour>())),
                (bench, colors) => bench with { Colors = Some(new LotColors(even, colors)) })).IfNone(Widget.Empty);

    private static Widget Ordered(StudioState state, MaterialFinish finish) {
        SelectedWalls walls = SelectedWalls.Of(state, finish);
        return state.Bench.Order.Exists(held => held.Of == walls) ? Widget.Empty : state.Brought(walls,
            new MaterialTarget.Surfaces(state.Targets).Reached(state.Document).Bind(reached => Placement.Laid(state, finish, reached)).Map(static run => Fin.Succ((run.Orders, run.Left)))
                | @catch(static error => !error.IsCancellation, static error => IO.pure(Fin.Fail<(Seq<MaterialOrder> Orders, int Left)>(error))),
            (bench, found) => bench with { Order = Some(new WallOrder(walls, found)) });
    }
}
