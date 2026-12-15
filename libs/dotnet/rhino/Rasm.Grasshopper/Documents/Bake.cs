using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public union BakeTarget(RhinoDoc, File3dm) {

    // --- [CONTEXT]

    internal BakeContext Context(Bake bake)
        => this switch {
            RhinoDoc document => new BakeContext(bake.Process, bake.Source, document, bake.Fallback.Map(static held => held.Duplicate()).ValueUnsafe(), bake.Pattern, bake.Meta),
            File3dm file => new BakeContext(bake.Process, bake.Source, file, bake.Fallback.Map(static held => held.Duplicate()).ValueUnsafe(), bake.Pattern, bake.Meta),
        };

    internal Action Layers(Bake bake)
        => this switch {
            RhinoDoc document => () => BakeContext.EnsureLayers(bake.Values, document, bake.Fallback.ValueUnsafe(), bake.Pattern, bake.Meta),
            File3dm file => () => BakeContext.EnsureLayers(bake.Values, file, bake.Fallback.ValueUnsafe(), bake.Pattern, bake.Meta),
        };

    // --- [OBJECTS]

    internal Seq<(BakeKey Key, Guid Id, BakeDataState State)> Baked(Guid source)
        => Seq(BakeDataState.Valid, BakeDataState.Expired)
            .Bind(state => this switch {
                RhinoDoc document => toSeq(BakeContext.FindBakedObjects(document, state)).Map(row => (Key: row.key, row.obj.Id, State: state)),
                File3dm file => toSeq(BakeContext.FindBakedObjects(file, state)).Map(row => (Key: row.key, row.obj.Id, State: state)),
            })
            .Filter(row => row.Key.ProcessGuid == source)
            .Strict();

    internal int Group()
        => this switch {
            RhinoDoc document => document.Groups.Add(),
            File3dm file => file.AllGroups.AddGroup(),
        };

    internal Fin<Guid> Write(BakeKey key, GeometryBase shape, ObjectAttributes styled, Option<Guid> prior)
        => this switch {
            RhinoDoc document => prior
                .Match(
                    Some: held =>
                        from replaced in Fault.Unless(document.Objects.Replace(held, shape, ignoreModes: true), RhinoReason.Declined, key)
                        from modified in Fault.Unless(document.Objects.ModifyAttributes(held, styled, quiet: true), RhinoReason.Declined, key)
                        select held,
                    None: () => Conversions.Present(document.Objects.Add(shape, styled)).ToFin(Fault.Of(RhinoReason.Declined, key)))
                .Bind(written => Conversions.Required(document.Objects.FindId(written), subject: key).Map(found => {
                    key.AssignToObject(found);
                    return written;
                })),
            File3dm file => Conversions.Present(file.Objects.Add(shape, styled)).ToFin(Fault.Of(RhinoReason.Declined, key)).Bind(written => (
                    from found in Conversions.Required(file.Objects.FindId(written), subject: key)
                    from keyed in Try.lift(fun(() => key.AssignToObject(found))).Run()
                    from replaced in Fault.Unless(prior.ForAll(file.Objects.Delete), RhinoReason.Declined, key)
                    select written)
                .MapFail(error => file.Objects.Delete(written) ? error : Error.Many(error, Fault.Of(RhinoReason.Declined, written)))),
        };

    internal bool Deleted(Guid id)
        => this switch {
            RhinoDoc document => Optional(document.Objects.FindId(id)).Exists(held => document.Objects.Delete(held, quiet: true, ignoreModes: true)),
            File3dm file => file.Objects.Delete(id),
        };

    internal bool Severed(Guid id) {
        Seq<string> keys = [
            BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
        ];
        return this switch {
            RhinoDoc document => Optional(document.Objects.FindId(id)).Exists(held => {
                using ObjectAttributes attributes = held.Attributes.Duplicate();
                keys.Iter(key => attributes.UserDictionary.Remove(key));
                return document.Objects.ModifyAttributes(held, attributes, quiet: true);
            }),
            File3dm file => Optional(file.Objects.FindId(id)).Exists(held => {
                keys.Iter(key => held.Attributes.UserDictionary.Remove(key));
                return true;
            }),
        };
    }
}

public sealed record Bake(string Process, Guid Source, ITree Values) {
    public StashOverwriteMode Edited { get; init; }
    public BakeUpdateMode Mode { get; init; } = BakeUpdateMode.Update;
    public UserPattern Pattern { get; init; }
    public MetaPattern Meta { get; init; }
    public Option<ObjectAttributes> Fallback { get; init; }
    public Func<IPear, ObjectAttributes, ObjectAttributes> Styled { get; init; } = static (_, attributes) => attributes;

    // --- [FACTORIES]

    public static Bake Named(string process, ITree values) => new(process, GeometryStashObject.NameToGuid(process), values);

    // --- [RECONCILIATION]

    public IO<Seq<Guid>> Into(BakeTarget target)
        => target switch {
            RhinoDoc document => Commits.Commit(document, $"{nameof(Bake)} {Process}", Reconciled(target), Some<Redraw>(new Redraw.AllViews(Deferred: true)))
                .Map(static committed => committed.Value),
            File3dm => Reconciled(target),
        };

    public static string[] Shapes(Func<Bake, Option<Bake>> rule, BakeContext context, BakeUpdateMode mode, params Seq<ITree> values)
        => rule(new Bake(context.ProcessName, context.ProcessGuid, Garden.MergeITrees([.. values])) {
            Mode = mode,
            Pattern = context.UserPattern,
            Meta = context.MetaPattern,
            Fallback = Optional(context.FallbackAttributes),
        })
            .Map(bake => Session.Run(IO.lift(() => Conversions.Required(
                        Optional(context.TargetDocument).Map(static document => (BakeTarget)document) | Optional(context.TargetFile3dm).Map(static file => (BakeTarget)file),
                        subject: context.ProcessName))
                    .Bind(bake.Into))
                .Map(static ids => ids.Map(static id => id.ToString()).ToArray())
                .IfFail(static _ => []))
            .IfNone(static () => []);

    private IO<Seq<Guid>> Reconciled(BakeTarget target)
        => (from layers in IO.lift(target.Layers(this))
            from context in use(() => target.Context(this), static held => held.FallbackAttributes.Dispose())
            from earlier in IO.lift(() => Mode is BakeUpdateMode.Add || Source == Guid.Empty ? [] : target.Baked(Source))
            from groups in IO.lift(() => toSeq(
                from twig in Values.AllTwigs.Index()
                from leaf in twig.Item.Pears.Index()
                where leaf.Item is not null
                let assistant = TypeAssistantServer.FindByType(leaf.Item.Type)
                where assistant is { ZupportsBake: true }
                let parts = Conversions.Rows(assistant.ToGeometry(leaf.Item))
                    .Map((shape, at) => (Slot: (Twig: twig.Index, Item: leaf.Index, Part: at), Shape: shape))
                    .Strict()
                where !parts.IsEmpty
                select (Pear: leaf.Item, Parts: parts)).Strict())
            let wanted = toHashSet(groups.Bind(static group => group.Parts.Map(static part => part.Slot)))
            let fates = toHashMap(
                from held in earlier.GroupBy(static row => (Twig: row.Key.TwigIndex, Item: row.Key.ItemIndex, Part: row.Key.PartIndex))
                let filled = wanted.Contains(held.Key)
                let skipped = Edited is StashOverwriteMode.Skip && filled && held.Any(static row => row.State is not BakeDataState.Valid)
                let writable = toSeq(held.Where(row => Edited is StashOverwriteMode.Overwrite || row.State is BakeDataState.Valid)).Map(static row => row.Id).Strict()
                select (held.Key, (Skipped: skipped, Prior: filled && !skipped ? writable.Head : None, Stale: skipped ? [] : writable.Skip(filled ? 1 : 0))))
            from written in groups.MapM(group => group.Parts.Filter(part => !fates.Find(part.Slot).Exists(static fate => fate.Skipped)).Strict() switch {
                { IsEmpty: true } => IO.pure(Seq<Guid>()),
                var writes => (
                    from prepared in use(() => context.SpecificAttributes(group.Pear))
                    let styled = Styled(group.Pear, prepared)
                    from owned in when(!ReferenceEquals(styled, prepared), Products.Acquired(IO.pure(styled)).Map(static _ => unit)).As()
                    from grouped in when(group.Parts.Count > 1, IO.lift(() => styled.AddToGroup(target.Group()))).As()
                    from texted in IO.lift(() => Optional(group.Pear.TryMeta()).ToSeq()
                        .Bind(static meta => toSeq(meta.Names())
                            .Filter(static name => !string.Equals(name[0], StandardNames.Rhino.Id[0], StringComparison.OrdinalIgnoreCase))
                            .Map(name => (Name: name.ToString(), Text: meta[name].ToString())))
                        .Iter(row => styled.SetUserString(row.Name, row.Text)))
                    from placed in writes.MapM(part =>
                        from shape in ReferenceEquals(part.Shape, group.Pear.Item) ? Products.Acquired(IO.lift(() => part.Shape.Duplicate())) : IO.pure(part.Shape)
                        from id in IO.lift(() => target.Write(
                            new BakeKey(Process, Source, part.Slot.Twig, part.Slot.Item, part.Slot.Part), shape, styled, fates.Find(part.Slot).Bind(static fate => fate.Prior)))
                        select id)
                    select placed).Bracket(),
            })
            let stale = toSeq(fates.Values).Bind(static fate => fate.Stale).Strict()
            from deleted in IO.lift(() => Fault.Unless(stale.Map(target.Deleted).Strict().ForAll(static removed => removed), RhinoReason.Declined, stale))
            let touched = earlier.Filter(static row => row.State is not BakeDataState.Valid).Map(static row => row.Id)
            from severed in when(Edited is StashOverwriteMode.Sever,
                IO.lift(() => Fault.Unless(touched.Map(target.Severed).Strict().ForAll(static severed => severed), RhinoReason.Declined, touched))).As()
            select written.Flatten()).Bracket();
}
