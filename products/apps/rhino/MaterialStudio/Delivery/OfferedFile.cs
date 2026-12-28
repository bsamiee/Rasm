using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Styling;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FileLoss(string Property, bool Approximated) {
    public Option<string> Reader { get; init; }
    public Option<string> Reason { get; init; }

    internal Key Key => new Key.Named(Property).Under(new Key.Named(Reader.IfNone("")));

    internal string Told {
        get {
            string held = Reader.Match(
                Some: reader => Approximated ? $"Approximated for {reader}" : $"Left out for {reader}",
                None: () => Approximated ? "Approximated" : "Left out");
            return Reason.Map(reason => $"{held}: {reason}").IfNone(held);
        }
    }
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
        TextureSet set => set with { Profile = asked.Profile },
        _ => format,
    });

    // --- [LOSSES]

    internal static IO<Unit> Weigh(StudioState state, Seq<OfferedFile> offered)
        => offered.Filter(file => !state.Bench.Delivery.Losses.ContainsKey(file.Key)).Strict() switch {
            [] => unitIO,
            [var first, ..] fresh => from source in first.Finish.Maps(Some(state.Document))
                                     from maps in MaterialBake.InBackground(source.Read(Texels, []))
                                     from losses in MaterialBake.InBackground(IO.lift(() => fresh.Map(file => (file.Key, Lost: file.Lost(maps))).Strict()))
                                     from kept in state.Bring(bench => bench with { Delivery = bench.Delivery with { Losses = bench.Delivery.Losses.AddOrUpdateRange(losses) } })
                                     select kept,
        };

    internal Fin<Seq<FileLoss>> Lost(MaterialMaps maps)
        => Format.Traverse(format => format.Fidelity(maps)).As().Map(rows =>
            toSeq(((OnObject || Format.IsNone ? MaterialLoss.Of(maps) : []).Map(static loss => new FileLoss(MaterialForm.Titled(loss.Property.Name), loss.Reduced))
                + rows.IfNone([]).Filter(static row => row.Rule.Fidelity is not Fidelity.Kept).Map(row =>
                    new FileLoss(MaterialForm.Titled(row.Property.Channel.Name), row.Rule.Fidelity is Fidelity.Approximated) {
                        Reader = Some(row.Reader).Filter(reader => !string.Equals(reader, Name, StringComparison.Ordinal)), Reason = row.Rule.Reason,
                    }))
                .DistinctBy(static loss => loss.Key)).Strict());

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

    private Item<OfferedFile> Shown(Option<Fin<Seq<FileLoss>>> losses)
        => losses.Match(
            Some: lost => lost.Match(
                Succ: rows => new Item<OfferedFile>(Name) {
                    Note = Some(Summary(rows)),
                    Body = rows.IsEmpty ? [] : [new Group<OfferedFile>(rows.Map<Row<OfferedFile>>(static loss =>
                        Row.Show<OfferedFile>(loss.Property, _ => new View.Text(loss.Told) { Role = TypeRole.Note }) with { Key = loss.Key })) { Name = "What it leaves behind" }],
                },
                Fail: error => new Item<OfferedFile>(Name) { Note = error.Message }),
            None: () => new Item<OfferedFile>(Name) { Progress = new Progress.Running(None) });

    internal static string Summary(Seq<FileLoss> losses) {
        (Seq<FileLoss> near, Seq<FileLoss> gone) = losses.Partition(static loss => loss.Approximated);
        return (Named(gone), Named(near)) switch {
            ("", "") => "Keeps every property of this material",
            (var left, "") => $"Leaves out {left}",
            ("", var close) => $"Approximates {close}",
            (var left, var close) => $"Leaves out {left}, approximates {close}",
        };

        static string Named(Seq<FileLoss> rows) => string.Join(", ", rows.Map(static loss => loss.Property.ToLowerInvariant()).Distinct());
    }
}
