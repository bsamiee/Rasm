using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Materials;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Styling;
using Rhino;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum JointLines { ByScale, BothEdges, Middle }

internal sealed record DeliverySettings {
    public int Texels { get; init; } = 2_048;
    public int Most { get; init; } = 4_096;
    public TextureSet Textures { get; init; } = TextureSet.Separate;
    public BakeSide Side { get; init; } = BakeSide.Front;
    public DrawingScale Drawn { get; init; } = DrawingScale.FromTerms(1, 20).ThrowIfFail();
    public MaterialUnitState Units { get; init; }
    public JointLines Joints { get; init; }
    public SheetSize Paper { get; init; } = SheetSize.A3;
    public SheetOrientation Orientation { get; init; } = SheetOrientation.Portrait;
    public DrawingScale Printed { get; init; } = DrawingScale.Full;
    public int Density { get; init; } = 300;
    public int Oldest { get; init; } = 30;
    internal HashMap<Key, Fin<Seq<PropertyFidelity>>> Losses { get; init; }
    internal Option<Seq<ViewedMaterial>> Viewed { get; init; }

    internal static ScaleSeries Series(DocumentUnits units)
        => units.Length.IsKnownUnitSystem(out UnitSystem system) && system is UnitSystem.Inches or UnitSystem.Feet ? ScaleSeries.Architectural : ScaleSeries.Iso5455;

    internal static string Named(DocumentUnits units, DrawingScale scale) => Series(units).Notation(scale).IfNone(scale.ToString);
}

internal sealed record OfferedFile(string Name, MaterialFinish Finish, Option<MaterialFormat> Format, bool OnObject) {
    private const int Texels = 256;

    internal Key Key => new Key.Named(Name).Under(new Key.Ordinal(unchecked((uint)HashCode.Combine(Finish.Design, Finish.Formed, Format, OnObject))));

    internal static Seq<OfferedFile> Repeating(StudioState state)
        => state.Finish.ToSeq().Bind(finish => new OfferedFile("Physically Based, for any Rhino", finish, None, OnObject: false)
            .Cons(Formats(state.Bench.Delivery).Map(format => new OfferedFile(format.Name, finish, Some(format), OnObject: false))));

    internal static Seq<OfferedFile> OfObject(StudioState state)
        => state.Finish.ToSeq().Bind(finish => Formats(state.Bench.Delivery).Map(format => new OfferedFile(format.Name, finish, Some(format), OnObject: true)));

    private static Seq<MaterialFormat> Formats(DeliverySettings asked) => MaterialFormat.Listed.Map(format => format switch {
        TextureSet => asked.Textures,
        _ => format,
    });

    // --- [LOSSES]

    internal static IO<Unit> Weigh(StudioState state, Seq<OfferedFile> offered)
        => offered.Filter(file => !state.Bench.Delivery.Losses.ContainsKey(file.Key)).Strict() switch {
            [] => unitIO,
            [var first, ..] fresh => from read in MaterialFiles.Maps(state, first.Finish, Texels)
                                     from losses in IO.lift(() => fresh.Map(file => (file.Key, Lost: file.Lost(read.Maps))).Strict()).OffMainThread
                                     from kept in state.Bring(bench => bench with { Delivery = bench.Delivery with { Losses = bench.Delivery.Losses.AddOrUpdateRange(losses) } })
                                     select kept,
        };

    internal Fin<Seq<PropertyFidelity>> Lost(MaterialMaps maps)
        => (Format.IsNone || (OnObject && DesignMaterial.Forming.IsFail) ? MaterialSampling.Losses(maps) : Fin.Succ(Seq<PropertyFidelity>()), Format.Traverse(format => format.Fidelity(maps)).As()).Apply(static (host, file) =>
            (host + file.IfNone([]).Filter(row => !host.Exists(held => held.Property == row.Property && held.Fidelity is Fidelity.Dropped)))
                .Filter(static row => row.IsSeen && row.Fidelity is not Fidelity.Kept).Strict()).As();

    private string Told(PropertyFidelity loss) {
        string held = (loss.Fidelity is Fidelity.Dropped, string.Equals(loss.Reader, Name, StringComparison.Ordinal)) switch {
            (true, true) => "Left out",
            (true, false) => LocalText.Write("Left out for {reader}", ("reader", loss.Reader)),
            (false, true) => "Approximated",
            (false, false) => LocalText.Write("Approximated for {reader}", ("reader", loss.Reader)),
        };
        return loss.Reason.Map(reason => $"{held}: {reason}").IfNone(held);
    }

    // --- [ROWS]

    internal static Items<StudioState, OfferedFile> Listed(string name, Func<StudioState, Seq<OfferedFile>> offered, string action, Func<StudioState, OfferedFile, IO<Unit>> save)
        => Row.Each<StudioState, OfferedFile>(name, state => Some(offered(state))) with {
            Ordered = false,
            Removable = false,
            Identity = Some<Func<OfferedFile, Key>>(static file => file.Key),
            Face = (state, file) => file.Shown(state.Bench.Delivery.Losses.Find(file.Key)) with { Actions = [Row.Run<OfferedFile>(action, held => save(state, held))] },
            Activated = Some(save),
            Viewed = Some<Func<StudioState, HashSet<Key>, IO<Unit>>>((state, _) => Weigh(state, offered(state))),
        };

    private Item<OfferedFile> Shown(Option<Fin<Seq<PropertyFidelity>>> losses)
        => losses.Match(
            Some: lost => lost.Match(
                Succ: rows => new Item<OfferedFile>(Name) {
                    Note = Some(Summary(rows)),
                    Body = rows.IsEmpty ? [] : [new Group<OfferedFile>(rows.Map<Row<OfferedFile>>(loss =>
                        Row.Show<OfferedFile>(loss.Property.Title, _ => new View.Text(Told(loss)) { Role = TypeRole.Note }) with {
                            Key = new Key.Named($"{loss.Property}").Under(new Key.Named(loss.Reader)),
                        })) { Name = "What it leaves behind" }],
                },
                Fail: error => new Item<OfferedFile>(Name) { Note = error.Message }),
            None: () => new Item<OfferedFile>(Name) { Progress = new Progress.Running(None) });

    internal static string Summary(Seq<PropertyFidelity> losses) {
        (Seq<PropertyFidelity> near, Seq<PropertyFidelity> gone) = losses.Partition(static loss => loss.Fidelity is Fidelity.Approximated);
        return (Named(gone), Named(near)) switch {
            ("", "") => "Keeps every property of this material",
            (var left, "") => LocalText.Write("Leaves out {left}", ("left", left)),
            ("", var close) => LocalText.Write("Approximates {close}", ("close", close)),
            (var left, var close) => LocalText.Write("Leaves out {left}, approximates {close}", ("left", left), ("close", close)),
        };

        static string Named(Seq<PropertyFidelity> rows) => string.Join(", ", rows.Map(static loss => loss.Property.Title.ToLowerInvariant()).Distinct());
    }
}
