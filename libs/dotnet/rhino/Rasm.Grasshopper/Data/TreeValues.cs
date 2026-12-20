using System.Collections.Generic;
using Grasshopper2.Data;
using Grasshopper2.Data.Rules;
using Grasshopper2.Extensions;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union Sites(SiteRule, string) {
    private static readonly Lock s_parser = new();

    internal readonly Fin<SiteRule> Rule
        => this switch {
            SiteRule rule => rule,
            string text => Parsed(text),
        };

    private static Fin<SiteRule> Parsed(string text) {
        lock (s_parser) {
            return Optional(SiteRule.TryParse(text, out string message))
                .ToFin(Fault.Of(RhinoReason.Unreadable, text, inner: Optional(message).Map(static reason => Error.New(reason))));
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TreeValues {
    extension<T>(Tree<T> tree) where T : notnull {
        public Fin<Tree<T>> Matching(Sites sites) => sites.Rule.Map(rule => Selection(tree, rule)(RemovalMethod.RemoveWhenFalse));

        public Fin<(Tree<T> Matched, Tree<T> Remaining)> Partitioned(Sites sites)
            => from rule in sites.Rule
               let slice = Selection(tree, rule)
               select (slice(RemovalMethod.RemoveWhenFalse), slice(RemovalMethod.RemoveWhenTrue));

        public IO<Tree<TOut>> Each<TOut>(Func<T, IO<TOut>> body) where TOut : notnull
            => tree.Each<TOut>((_, pear) => body(pear.Item).Map(value => Garden.Pear(value, pear.Meta)));

        public IO<Tree<TOut>> Each<TOut>(Func<Site, Pear<T>, IO<Pear<TOut>>> body) where TOut : notnull
            => toSeq(tree.Paths.Forwards.Index()).MapM(row => tree.Twigs[row.Index] is { ItemCount: > 0 } twig
                    ? toSeq(twig.Pears.Index()).MapM(item => item.Item is { } pear
                            ? IO.pure(pear).Bind(value => body(new Site(row.Item, item.Index), value)).Map(static Pear<TOut>? (held) => held).Try().Run().As()
                            : IO.pure(Fin.Succ<Pear<TOut>?>(value: null)))
                        .Map(pears => pears.Traverse(static result => result).As().Map(static held => Garden.TwigFromPears(held)))
                    : IO.pure(Fin.Succ(Garden.TwigNulls<TOut>(tree.Twigs[row.Index].LeafCount))))
                .Bind(branches => IO.lift(branches.Traverse(static result => result).As().Map(twigs => Garden.TreeFromTwigs(tree.Paths, twigs))));

        public Fin<Tree<TOut>> MapPears<TOut>(Func<Site, Pear<T>, Fin<Pear<TOut>>> map, CancellationToken cancellationToken = default) where TOut : notnull
            => Mapped(tree.Paths, (path, index) => tree.Twigs[index].MapPears((item, pear) => map(new Site(path, item), pear), cancellationToken),
                Garden.TreeFromTwigs, cancellationToken);

        internal Fin<Tree<TOut>> MapItems<TOut>(Func<T, Fin<TOut>> map, CancellationToken cancellationToken = default) where TOut : notnull
            => tree.MapPears((_, pear) => map(pear.Item).Map(value => Garden.Pear(value, pear.Meta)), cancellationToken);

        public Fin<Tree<T>> EditSites(IEnumerable<(Site Site, Pear<T>? Pear)> changes)
            => Edited(tree, changes, extend: false);

        public Fin<Tree<T>> UpsertSites(IEnumerable<(Site Site, Pear<T>? Pear)> changes)
            => Edited(tree, changes, extend: true);

        public IO<Tree<T>> Modified(Func<Modifiers, Modifiers> modifiers) => IO.lift(environment => modifiers(Modifiers.Empty).Apply(tree, environment.Token));
    }

    extension<T>(Twig<T> twig) where T : notnull {
        public Fin<Twig<TOut>> MapPears<TOut>(Func<int, Pear<T>, Fin<Pear<TOut>>> map, CancellationToken cancellationToken = default) where TOut : notnull
            => MapTwig(twig, twig.Pears, map, cancellationToken);
    }

    extension(ITwig twig) {
        public Fin<Twig<T>> MapPears<T>(Func<int, IPear, Fin<Pear<T>>> map, CancellationToken cancellationToken = default) where T : notnull
            => MapTwig(twig, twig.Pears, map, cancellationToken);

        internal Fin<ITwig> MapPears(Func<int, IPear, Fin<IPear>> map, CancellationToken cancellationToken)
            => Mapped(twig.Pears, map, cancellationToken).Map(static pears => Garden.ITwigFromPears(pears));
    }

    extension(ITree tree) {
        internal ITree WithFirst(Option<object> item)
            => toSeq(tree.EnumerateLeaves()).Find(leaf => leaf.Pear is not null || tree.ItemCount is 0)
                .Map(leaf => tree.WithSite(leaf.Site, item.Map(value => leaf.Pear?.WithItem(value) ?? Garden.IPear(value)).ValueUnsafe()))
                .IfNone(() => item.Map(value => Garden.MergeITrees(tree,
                    Garden.ITreeFromIPears(tree.Paths.First ?? Grasshopper2.Data.Path.Zero, [Garden.IPear(value)]))).IfNone(tree));

        public Fin<Tree<T>> MapPears<T>(Func<Site, IPear, Fin<Pear<T>>> map, CancellationToken cancellationToken = default) where T : notnull
            => Mapped(tree.Paths, (path, index) => tree.Twigs[index].MapPears((item, pear) => map(new Site(path, item), pear), cancellationToken),
                Garden.TreeFromTwigs, cancellationToken);

        public Fin<ITree> MapPears(Func<Site, IPear, Fin<IPear>> map, CancellationToken cancellationToken = default)
            => Mapped(tree.Paths, (path, index) => tree.Twigs[index].MapPears((item, pear) => map(new Site(path, item), pear), cancellationToken),
                Garden.ITreeFromITwigs, cancellationToken);

        public Fin<ITree> Transformed(Transform transform, CancellationToken cancellationToken = default)
            => Fault.Unless(transform.IsValid, RhinoReason.Invalid, transform).Bind(_ => tree.MapPears((site, pear) =>
                Try.lift(() => TypeAssistantServer.Transform(pear, transform, out IPear moved) && moved is not null
                    ? Fin.Succ(moved)
                    : Fault.Of(RhinoReason.Declined, (site, pear.Type))).Run(), cancellationToken));

        public Fin<Tree<T>> Converted<T>(CancellationToken cancellationToken = default, Merit maximum = Merit.Weird) where T : notnull
            => tree is Tree<T> typed ? typed : tree.MapPears((site, pear) => pear.Converted<T>(site, maximum), cancellationToken);
    }

    extension(IPear pear) {
        public Fin<Pear<T>> Converted<T>(object? subject = null, Merit maximum = Merit.Weird) where T : notnull
            => pear is Pear<T> typed ? typed : ConversionServer.ConvertPear(pear, out Pear<T> converted, out Merit merit, out string explanation)
                && converted is not null && merit <= maximum
                    ? converted
                    : Fault.Of(RhinoReason.Mismatched, (subject, pear.Type, Target: typeof(T), merit),
                        inner: Optional(explanation).Map(static reason => Error.New(reason)));
    }

    private static Func<RemovalMethod, Tree<T>> Selection<T>(Tree<T> tree, SiteRule rule) where T : notnull {
        Seq<(Grasshopper2.Data.Path Path, Twig<T> Twig, bool Match, bool[] Pattern)> branches = (
            from row in toSeq(tree.Paths.Forwards.Index())
            let twig = tree.Twigs[row.Index]
            let match = rule.IsMatch(row.Item)
            select (row.Item, twig, match, match && rule.HasItemRule ? Enumerable.Range(0, twig.LeafCount).Select(rule.IsMatch).ToArray() : [])).Strict();
        return removal => branches.Choose(branch => branch switch {
            { Match: true } when rule.HasItemRule => Some((branch.Path, Twig: branch.Twig.RemovePattern(branch.Pattern, removal))),
            _ when branch.Match == (removal is RemovalMethod.RemoveWhenFalse) => Some((branch.Path, branch.Twig)),
            _ => None,
        }).Strict() switch {
            var kept when kept.Count == tree.PathCount && !rule.HasItemRule => tree,
            var kept => Garden.TreeFromTwigs(Paths.FromSortedUnchecked([.. kept.Map(static row => row.Path)]), kept.Map(static row => row.Twig)),
        };
    }

    private static Fin<Tree<T>> Edited<T>(Tree<T> tree, IEnumerable<(Site Site, Pear<T>? Pear)> changes, bool extend) where T : notnull
        => from rows in Conversions.Unique(toSeq(changes).Strict(), static row => row.Site)
           from valid in rows.Traverse(row => extend || tree.IsCoincidentWith(row.Site)
               ? Fault.Unless(row.Site.Item < Array.MaxLength, RhinoReason.OutOfRange, row.Site)
               : Fin.Fail<Unit>(Fault.Of(tree.Paths.Exists(row.Site.Path) ? RhinoReason.OutOfRange : RhinoReason.Missing, row.Site))).As()
           let edits = rows.ToLookup(static row => row.Site.Path)
           let growth = edits.Select(branch => (Last: branch.Max(static row => row.Site.Item), Branch: tree.Paths.Index(branch.Key)))
           from capacity in Fault.Unless(!extend || growth.Sum(row => long.Max(0, 1L + row.Last - (row.Branch < 0 ? 0 : tree.Twigs[row.Branch].LeafCount)))
               <= int.MaxValue - (long)tree.LeafCount, RhinoReason.OutOfRange, tree.LeafCount)
           let added = edits.Select(static branch => branch.Key).Where(path => extend && !tree.Paths.Exists(path)).ToArray()
           select Replaced(tree, added.Length == 0 ? tree.Paths : Paths.FromUnsorted(tree.Paths.Forwards.Concat(added)), edits);

    private static Tree<T> Replaced<T>(Tree<T> tree, Paths paths, ILookup<Grasshopper2.Data.Path, (Site Site, Pear<T>? Pear)> edits) where T : notnull
        => edits.Count == 0 ? tree : Garden.TreeFromTwigs(paths, paths.Forwards.Index().Select(row =>
            (ReferenceEquals(paths, tree.Paths) ? Some(row.Index) : Conversions.Present(tree.Paths.Index(row.Item)))
                .Match(Some: index => tree.Twigs[index], None: Garden.TwigEmpty<T>) switch {
                    var twig when edits.Contains(row.Item) => Replaced(twig, edits[row.Item].ToDictionary(static edit => edit.Site.Item, static edit => edit.Pear)),
                    var twig => twig,
                }).ToArray());

    private static Twig<T> Replaced<T>(Twig<T> twig, Dictionary<int, Pear<T>?> edits) where T : notnull
        => (Count: int.Max(twig.LeafCount, edits.Keys.Max() + 1), Blank: twig.ItemCount == 0 && edits.Values.All(static pear => pear is null)) switch {
            { Blank: true } shape => Garden.TwigNulls<T>(shape.Count),
            var shape => Garden.TwigFromPears(Enumerable.Range(0, shape.Count).Select(item => edits.TryGetValue(item, out Pear<T>? pear)
                ? pear
                : item < twig.LeafCount ? twig[item] : null)),
        };

    private static Fin<Twig<TOut>> MapTwig<TIn, TOut>(ITwig twig, IEnumerable<TIn?> pears, Func<int, TIn, Fin<Pear<TOut>>> map, CancellationToken cancellationToken)
        where TIn : class, IPear where TOut : notnull
        => twig.ItemCount == 0 ? Garden.TwigNulls<TOut>(twig.LeafCount) : Mapped(pears, map, cancellationToken).Map(static held => Garden.TwigFromPears(held));

    private static Fin<TTree> Mapped<TTwig, TTree>(Paths paths, Func<Grasshopper2.Data.Path, int, Fin<TTwig>> branch, Func<Paths, IEnumerable<TTwig>, TTree> built,
        CancellationToken cancellationToken)
        => Traversed(paths.Forwards, (index, path) => branch(path, index), cancellationToken).Map(twigs => built(paths, twigs));

    private static Fin<Seq<TOut?>> Mapped<TIn, TOut>(IEnumerable<TIn?> pears, Func<int, TIn, Fin<TOut>> map, CancellationToken cancellationToken)
        where TIn : class, IPear where TOut : class, IPear
        => Traversed(pears, (index, pear) => pear is null ? Fin.Succ<TOut?>(value: null) : map(index, pear).Map(static TOut? (held) => held), cancellationToken);

    private static Fin<Seq<TOut>> Traversed<TIn, TOut>(IEnumerable<TIn> items, Func<int, TIn, Fin<TOut>> map, CancellationToken token) {
        Fin<Seq<TOut>> result = toSeq(items.Index().TakeWhile(_ => !token.IsCancellationRequested)).Traverse(row => map(row.Index, row.Item)).As();
        return token.IsCancellationRequested ? Errors.Cancelled : result;
    }
}
