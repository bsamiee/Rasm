using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union BakeTarget(RhinoDoc, File3dm) {
    private static readonly Seq<BakeDataState> s_states = [BakeDataState.Valid, BakeDataState.Expired];
    private static readonly Seq<string> s_keys = [
        BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
    ];

    // --- [CONTEXT]

    internal BakeContext Context(Bake bake)
        => this switch {
            RhinoDoc document => new BakeContext(bake.Process, Conversions.Unset(bake.Source), document, bake.Fallback.Map(static held => held.Duplicate()).ValueUnsafe(), bake.Pattern, bake.Meta),
            File3dm file => new BakeContext(bake.Process, Conversions.Unset(bake.Source), file, bake.Fallback.Map(static held => held.Duplicate()).ValueUnsafe(), bake.Pattern, bake.Meta),
        };

    internal Action Layers(Bake bake)
        => this switch {
            RhinoDoc document => () => BakeContext.EnsureLayers(bake.Values, document, bake.Fallback.ValueUnsafe(), bake.Pattern, bake.Meta),
            File3dm file => () => BakeContext.EnsureLayers(bake.Values, file, bake.Fallback.ValueUnsafe(), bake.Pattern, bake.Meta),
        };

    // --- [OBJECTS]

    internal Seq<(BakeKey Key, Guid Id, BakeDataState State)> Baked(Guid source)
        => (this switch {
            RhinoDoc document => s_states.Bind(state => toSeq(BakeContext.FindBakedObjects(document, state)).Map(row => (Key: row.key, row.obj.Id, State: state))),
            File3dm file => s_states.Bind(state => toSeq(BakeContext.FindBakedObjects(file, state)).Map(row => (Key: row.key, row.obj.Id, State: state))),
        })
            .Filter(row => row.Key.ProcessGuid == source)
            .Strict();

    internal int Group()
        => this switch {
            RhinoDoc document => document.Groups.Add(),
            File3dm file => file.AllGroups.AddGroup(),
        };

    internal IO<Guid> Write(BakeKey key, GeometryBase shape, ObjectAttributes styled, Option<Guid> prior)
        => this switch {
            RhinoDoc document =>
                from written in prior.Match(
                    Some: held => ObjectEdits.Replace(document, held, shape, ObjectModes.Ignored)
                        .Bind(replaced => IO.lift(() => Fault.Unless(document.Objects.ModifyAttributes(replaced, styled, quiet: true), RhinoReason.Declined, key).Map(_ => replaced))),
                    None: () => ObjectEdits.Add(document, [new GeometryPair(shape, Some(styled))]).Bind(added => IO.lift(added.Head.ToFin(Fault.Of(RhinoReason.Declined, key)))))
                from found in IO.lift(() => Conversions.Required(document.Objects.FindId(written), subject: key))
                from keyed in IO.lift(fun(() => key.AssignToObject(found)))
                select written,
            File3dm file => IO.lift(() => Conversions.Present(file.Objects.Add(shape, styled)).ToFin(Fault.Of(RhinoReason.Declined, key)).Bind(Fin<Guid> (Guid written) => (
                    from found in Conversions.Required(file.Objects.FindId(written), subject: key)
                    from keyed in Try.lift(fun(() => key.AssignToObject(found))).Run()
                    from replaced in Fault.Unless(prior.ForAll(file.Objects.Delete), RhinoReason.Declined, key)
                    select written)
                .MapFail(Error (Error error) => file.Objects.Delete(written) ? error : Error.Many(error, Fault.Of(RhinoReason.Declined, written))))),
        };

    internal IO<Unit> Deleted(Seq<Guid> ids)
        => this switch {
            RhinoDoc document => ObjectEdits.Remove(document, new ObjectTarget.Ids(ids), Prune.Delete, Some(ObjectModes.Ignored)).Map(static _ => unit),
            File3dm file => IO.lift(() => ids.Traverse(id => Optional(file.Objects.FindId(id))
                    .ToFin(Fault.Of(RhinoReason.Declined, id))
                    .Bind(held => Fault.Unless(file.Objects.Delete(held.Id), RhinoReason.Declined, id)))
                .As()
                .Map(static _ => unit)),
        };

    internal Fin<Unit> Severed(Guid id)
        => this switch {
            RhinoDoc document => Optional(document.Objects.FindId(id)).ToFin(Fault.Of(RhinoReason.Declined, id)).Bind(held => {
                using ObjectAttributes? attributes = held.Attributes.Duplicate();
                return Optional(attributes)
                    .ToFin(Fault.Of(RhinoReason.Unfinished, id))
                    .Map(copy => s_keys.Iter(key => copy.UserDictionary.Remove(key)).Return(copy))
                    .Bind(copy => Fault.Unless(document.Objects.ModifyAttributes(held, copy, quiet: true), RhinoReason.Declined, id));
            }),
            File3dm file => Optional(file.Objects.FindId(id)).ToFin(Fault.Of(RhinoReason.Declined, id)).Map(held => s_keys.Iter(key => held.Attributes.UserDictionary.Remove(key))),
        };
}

public sealed record Bake(string Process, Option<Guid> Source, ITree Values) {
    public StashOverwriteMode Edited { get; init; }
    public BakeUpdateMode Mode { get; init; } = BakeUpdateMode.Update;
    public UserPattern Pattern { get; init; }
    public MetaPattern Meta { get; init; }
    public Option<ObjectAttributes> Fallback { get; init; }
    public Func<IPear, ObjectAttributes, ObjectAttributes> Styled { get; init; } = static (_, attributes) => attributes;

    // --- [FACTORIES]

    public static Bake Named(string process, ITree values) => new(process, GeometryStashObject.NameToGuid(process), values);

    // --- [RECONCILIATION]

    public IO<Seq<Guid>> Into(BakeTarget target) => Committed(target, Process, Reconciled(target));

    public static string[] Shapes(Func<Bake, Option<Bake>> rule, BakeContext context, BakeUpdateMode mode, params Seq<(Guid Source, ITree Values)> outputs)
        => outputs.Choose(output => rule(new Bake(context.ProcessName, Conversions.Present(output.Source), output.Values) {
            Mode = mode,
            Pattern = context.UserPattern,
            Meta = context.MetaPattern,
            Fallback = Optional(context.FallbackAttributes),
        })).Strict() switch {
            { IsEmpty: true } => [],
            var bakes => Session.Run(IO.lift(() => Conversions.Required(
                        Optional(context.TargetDocument).Map(static document => (BakeTarget)document) | Optional(context.TargetFile3dm).Map(static file => (BakeTarget)file),
                        subject: context.ProcessName))
                    .Bind(target => Committed(target, context.ProcessName, bakes.MapM(bake => bake.Reconciled(target)).Map(static written => written.Flatten()))))
                .Map(static ids => ids.Map(static id => id.ToString()).ToArray())
                .IfFail(static _ => []),
        };

    private static IO<T> Committed<T>(BakeTarget target, string process, IO<T> work)
        => target switch {
            RhinoDoc document => Commits.Commit(document, $"{nameof(Bake)} {process}", work, Some<Redraw>(new Redraw.AllViews(Deferred: true))).Map(static committed => committed.Value),
            File3dm => work,
        };

    private IO<Seq<Guid>> Reconciled(BakeTarget target)
        => (from layers in IO.lift(target.Layers(this))
            from context in use(() => target.Context(this), static held => held.FallbackAttributes.Dispose())
            from earlier in IO.lift(() => Source.Filter(_ => Mode is not BakeUpdateMode.Add).ToSeq().Bind(target.Baked))
            let entries = toSeq(
                from twig in Values.AllTwigs.Index()
                from leaf in twig.Item.Pears.Index()
                where leaf.Item is not null
                let assistant = TypeAssistantServer.FindByType(leaf.Item.Type)
                where assistant is { ZupportsBake: true }
                let parts = Conversions.Rows(assistant.ToGeometry(leaf.Item))
                    .Map((shape, at) => (Slot: (Twig: twig.Index, Item: leaf.Index, Part: at), Shape: shape))
                    .Strict()
                where !parts.IsEmpty
                select new Entry(leaf.Item, parts)).Strict()
            let fates = Fates(earlier, toHashSet(entries.Bind(static entry => entry.Parts.Map(static part => part.Slot))))
            from written in entries.MapM(entry => Placed(target, context, entry, fates))
            let stale = toSeq(fates.Values).Bind(static fate => fate.Stale).Strict()
            from deleted in target.Deleted(stale)
            let touched = earlier.Filter(static row => row.State is not BakeDataState.Valid).Map(static row => row.Id)
            from severed in when(Edited is StashOverwriteMode.Sever,
                IO.lift(() => touched.Traverse(target.Severed).As()).Map(static _ => unit)).As()
            select written.Flatten()).Bracket();

    private HashMap<(int Twig, int Item, int Part), Fate> Fates(Seq<(BakeKey Key, Guid Id, BakeDataState State)> earlier, HashSet<(int Twig, int Item, int Part)> wanted)
        => toHashMap(
            from held in earlier.GroupBy(static row => (Twig: row.Key.TwigIndex, Item: row.Key.ItemIndex, Part: row.Key.PartIndex))
            let filled = wanted.Contains(held.Key)
            let skipped = Edited is StashOverwriteMode.Skip && filled && held.Any(static row => row.State is not BakeDataState.Valid)
            let writable = toSeq(held.Where(row => Edited is StashOverwriteMode.Overwrite || row.State is BakeDataState.Valid)).Map(static row => row.Id).Strict()
            select (held.Key, new Fate(skipped, filled && !skipped ? writable.Head : None, skipped ? [] : writable.Skip(filled ? 1 : 0))));

    private IO<Seq<Guid>> Placed(BakeTarget target, BakeContext context, Entry entry, HashMap<(int Twig, int Item, int Part), Fate> fates)
        => entry.Parts.Filter(part => !fates.Find(part.Slot).Exists(static fate => fate.Skipped)).Strict() switch {
            { IsEmpty: true } => IO.pure(Seq<Guid>()),
            var writes => (
                from prepared in use(() => context.SpecificAttributes(entry.Pear))
                let styled = Styled(entry.Pear, prepared)
                from owned in when(!ReferenceEquals(styled, prepared), Products.Acquired(IO.pure(styled)).Map(static _ => unit)).As()
                from grouped in when(entry.Parts.Count > 1, IO.lift(() => styled.AddToGroup(target.Group()))).As()
                from texted in IO.lift(() => entry.Texted(styled))
                from placed in writes.MapM(part => Written(target, entry, part, styled, fates.Find(part.Slot).Bind(static Option<Guid> (fate) => fate.Prior)))
                select placed).Bracket(),
        };

    private IO<Guid> Written(BakeTarget target, Entry entry, ((int Twig, int Item, int Part) Slot, GeometryBase Shape) part, ObjectAttributes styled, Option<Guid> prior)
        => entry.Owned(part.Shape).Bind(shape => target.Write(new BakeKey(Process, Conversions.Unset(Source), part.Slot.Twig, part.Slot.Item, part.Slot.Part), shape, styled, prior));

    private sealed record Entry(IPear Pear, Seq<((int Twig, int Item, int Part) Slot, GeometryBase Shape)> Parts) {
        internal IO<GeometryBase> Owned(GeometryBase shape)
            => ReferenceEquals(shape, Pear.Item) switch {
                true => Products.Acquired(IO.lift(shape.Duplicate)),
                false => IO.pure(shape),
            };

        internal Unit Texted(ObjectAttributes styled)
            => Optional(Pear.TryMeta()).ToSeq()
                .Bind(static meta => toSeq(meta.Names())
                    .Filter(static name => !string.Equals(name[0], StandardNames.Rhino.Id[0], StringComparison.OrdinalIgnoreCase))
                    .Map(name => (Name: name.ToString(), Text: meta[name].ToString())))
                .Iter(row => styled.SetUserString(row.Name, row.Text));
    }

    private sealed record Fate(bool Skipped, Option<Guid> Prior, Seq<Guid> Stale);
}
