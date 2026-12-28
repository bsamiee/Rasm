using System.Collections.Generic;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Data.Rules;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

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
    extension(IParameter parameter) {
        public Fin<Tree<T>> Solved<T>(CancellationToken cancellationToken = default) where T : notnull
            => cancellationToken.IsCancellationRequested ? Errors.Cancelled
                : parameter.State?.Data?.Tree() switch {
                    Tree<T> typed => typed,
                    null => Fault.Of(RhinoReason.Missing, parameter.InstanceId),
                    var tree => Try.lift(() => tree.MapPears((site, pear) => pear switch {
                        Pear<T> native => Fin.Succ(native),
                        { Item: T item } => Garden.Pear(item, pear.Meta),
                        _ => Fault.Of(RhinoReason.Mismatched, (parameter.InstanceId, site, pear.Type, typeof(T))),
                    }, cancellationToken)).Run(),
                };
    }

    extension<T>(Tree<T> tree) where T : notnull {
        public Fin<Tree<T>> Matching(params Seq<Sites> sites)
            => from rules in sites.Traverse(static site => site.Rule).As()
               select Selected(tree, Selection(tree, rules), RemovalMethod.RemoveWhenFalse);

        public Fin<(Tree<T> Matched, Tree<T> Remaining)> Partitioned(params Seq<Sites> sites)
            => from rules in sites.Traverse(static site => site.Rule).As()
               let branches = Selection(tree, rules).ToArray()
               select (Selected(tree, branches, RemovalMethod.RemoveWhenFalse), Selected(tree, branches, RemovalMethod.RemoveWhenTrue));

        public IO<Tree<TOut>> Each<TOut>(Func<T, IO<TOut>> body) where TOut : notnull
            => tree.Each((_, pear) => body(pear.Item).Map(value => Garden.Pear(value, pear.Meta)));

        public IO<Tree<TOut>> Each<TOut>(Func<Site, Pear<T>, IO<Pear<TOut>>> body) where TOut : notnull {
            IO<Twig<TOut>> Branch(Grasshopper2.Data.Path path, Twig<T> twig)
                => twig.ItemCount is 0 ? IO.pure(Garden.TwigNulls<TOut>(twig.LeafCount))
                    : Calls.Each(toSeq(twig.Pears.Index()).Map(item => item.Item is { } pear
                        ? IO.pure(pear).Bind(value => body(new Site(path, item.Index), value)).Map(static Pear<TOut>? (held) => held)
                        : IO.pure<Pear<TOut>?>(value: null))).Map(static pears => Garden.TwigFromPears(pears));

            return Calls.Each(toSeq(tree.Paths.Zip(tree.AllTwigs, Branch))).Map(branches => Garden.TreeFromTwigs(tree.Paths, branches));
        }

        public Fin<Tree<TOut>> MapPears<TOut>(Func<Site, Pear<T>, Fin<Pear<TOut>>> map, CancellationToken cancellationToken = default) where TOut : notnull
            => Mapped(tree.Paths, (path, index) => tree.Twigs[index].MapPears((item, pear) => map(new Site(path, item), pear), cancellationToken),
                Garden.TreeFromTwigs, cancellationToken);

        public Fin<Tree<TOut>> MapItems<TOut>(Func<T, Fin<TOut>> map, CancellationToken cancellationToken = default) where TOut : notnull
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
        internal ITwig WithValues(ITwig values, bool compact)
            => compact && twig.NullCount > 0 && values.NullCount is 0
                ? Garden.ITwigFromPears(toSeq(twig.Pears).Scan((Next: 0, Pear: (IPear?)null), (row, prior) => prior is null
                    ? (row.Next, Pear: null)
                    : (Next: row.Next + 1, Pear: row.Next < values.LeafCount ? prior.WithItem(values.ItemAt(row.Next)) : null))
                    .Tail.Map(static row => row.Pear).Concat(values.Pears.Skip(twig.ItemCount)))
                : twig.LeafCount == values.LeafCount ? values.MergeMetaData(twig, MergeBehaviour.Keep)
                : twig.MetaCount is 0 ? values : Garden.ITwigFromPears(values.Pears.Select((pear, index) =>
                    pear is not null && index < twig.LeafCount && twig[index] is { } prior ? prior.WithItem(pear.Item) : pear));

        public Fin<Twig<T>> MapPears<T>(Func<int, IPear, Fin<Pear<T>>> map, CancellationToken cancellationToken = default) where T : notnull
            => MapTwig(twig, twig.Pears, map, cancellationToken);

        internal Fin<ITwig> MapPears(Func<int, IPear, Fin<IPear>> map, CancellationToken cancellationToken)
            => Mapped(twig.Pears, map, cancellationToken).Map(static pears => Garden.ITwigFromPears(pears));
    }

    extension(ITree tree) {
        internal Site FirstSite(Access access)
            => access is Access.Item && tree.LeafCount > 0
                ? tree.EnumerateLeaves().First(leaf => leaf.Pear is not null || tree.ItemCount is 0).Site
                : new Site(tree.Paths.First ?? Grasshopper2.Data.Path.Zero, 0);

        internal ITree WithPear(Site site, IPear? pear, bool preserve)
            => tree.IsCoincidentWith(site)
                ? tree.WithSite(site, preserve && pear is not null && tree.Pears[site] is { } prior ? prior.WithItem(pear.Item) : pear)
                : pear is null ? tree : UpsertPear(tree, site, pear);

        internal ITree WithData(Site site, Access access, ITree data, bool preserve, bool compact, int leaf = 0)
            => access switch {
                Access.Item => tree.WithPear(site, leaf < data.LeafCount ? data.Pears[leaf] : null, preserve),
                Access.Twig => tree.WithBranch(site.Path, data.PathCount > 0 ? data.Twigs[0] : Garden.ITwigEmpty(), preserve, compact),
                Access.Tree => compact ? tree.WithValues(data) : data,
            };

        internal ITree WithBranch(Grasshopper2.Data.Path path, ITwig twig, bool preserve, bool compact = false)
            => tree.Paths.Index(path) is >= 0 and var index
                ? Garden.ITreeFromITwigs(tree.Paths, tree.AllTwigs.Select((before, i) => i != index ? before
                    : preserve ? before.WithValues(twig, compact) : twig))
                : Garden.MergeITrees(tree, Garden.ITreeFromITwigs(new Paths(path), [twig]));

        internal ITree WithValues(ITree values)
            => tree.PathCount is 0 ? values : Garden.ITreeFromITwigs(Resized(tree.Paths, values.PathCount),
                values.AllTwigs.Select((next, index) => index < tree.PathCount ? tree.Twigs[index].WithValues(next, compact: true) : next));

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

        public Fin<Tree<T>> Converted<T>(Merit maximum = Merit.Weird, CancellationToken cancellationToken = default) where T : notnull
            => cancellationToken.IsCancellationRequested ? Errors.Cancelled
                : tree is Tree<T> typed ? typed : tree.MapPears((site, pear) => pear.Converted<T>(site, maximum), cancellationToken);
    }

    extension(IPear pear) {
        public Fin<Pear<T>> Converted<T>(object? subject = null, Merit maximum = Merit.Weird) where T : notnull
            => pear is Pear<T> typed ? typed : ConversionServer.ConvertPear(pear, out Pear<T> converted, out Merit merit, out string explanation)
                && converted is not null && merit <= maximum
                    ? converted
                    : Fault.Of(RhinoReason.Mismatched, (subject, pear.Type, Target: typeof(T), merit),
                        inner: Optional(explanation).Map(static reason => Error.New(reason)));
    }

    private static ITree UpsertPear(ITree tree, Site site, IPear pear) {
        ITwig twig = tree.Paths.Exists(site.Path) ? tree.Twigs[site.Path] : Garden.ITwigEmpty();
        IEnumerable<IPear?> leaves = twig.Pears.Concat(Enumerable.Repeat<IPear?>(element: null, site.Item - twig.LeafCount)).Append(pear);
        return tree.WithBranch(site.Path, Garden.ITwigFromPears(leaves), preserve: false);
    }

    private static Paths Resized(Paths paths, int count)
        => (count - paths.Count) switch {
            0 => paths,
            < 0 => new Paths(paths.Take(count)),
            var add when paths[^1].LastElement <= int.MaxValue - add =>
                new Paths(paths.Concat(Paths.CreateConsecutive(add, paths[^1].ReplaceLastElement(paths[^1].LastElement + 1), paths[^1].Length - 1))),
            var add => new Paths(paths.Concat(Paths.CreateConsecutive(add, paths[^1].AppendElement(0), paths[^1].Length))),
        };

    private static IEnumerable<(Grasshopper2.Data.Path Path, Twig<T> Twig, bool Whole, bool[]? Pattern)> Selection<T>(Tree<T> tree, Seq<SiteRule> rules)
        where T : notnull
        => tree.Paths.Zip(tree.AllTwigs, (path, twig) => {
            SiteRule[] matches = [.. rules.Where(rule => rule.IsMatch(path))];
            bool whole = matches.Any(static rule => !rule.HasItemRule);
            return (path, twig, whole, whole || matches.Length is 0 ? null
                : Enumerable.Range(0, twig.LeafCount).Select(index => matches.Any(rule => rule.IsMatch(index))).ToArray());
        });

    private static Tree<T> Selected<T>(Tree<T> tree, IEnumerable<(Grasshopper2.Data.Path Path, Twig<T> Twig, bool Whole, bool[]? Pattern)> branches,
        RemovalMethod removal) where T : notnull {
        bool matches = removal is RemovalMethod.RemoveWhenFalse;
        Seq<(Grasshopper2.Data.Path Path, Twig<T> Twig)> kept = toSeq(branches).Choose(branch => branch switch {
            { Pattern: { Length: > 0 } pattern } => Some((branch.Path, branch.Twig.RemovePattern(pattern, removal))),
            { Pattern: { } } => Some((branch.Path, branch.Twig)),
            _ when branch.Whole == matches => Some((branch.Path, branch.Twig)),
            _ => None,
        }).Strict();
        return kept.Count == tree.PathCount && kept.Zip(toSeq(tree.AllTwigs), static (row, prior) => ReferenceEquals(row.Twig, prior)).ForAll(identity)
            ? tree : Garden.TreeFromTwigs(new Paths(kept.Map(static row => row.Path)), kept.Map(static row => row.Twig));
    }

    private static Fin<Tree<T>> Edited<T>(Tree<T> tree, IEnumerable<(Site Site, Pear<T>? Pear)> changes, bool extend) where T : notnull
        => from rows in Conversions.Unique(toSeq(changes).Strict(), static row => row.Site)
           from valid in rows.Traverse(row => extend || tree.IsCoincidentWith(row.Site)
               ? Fault.Unless(row.Site.Item < System.Array.MaxLength, RhinoReason.OutOfRange, row.Site)
               : Fault.Of(tree.Paths.Exists(row.Site.Path) ? RhinoReason.OutOfRange : RhinoReason.Missing, row.Site)).As()
           let edits = rows.ToLookup(static row => row.Site.Path)
           let growth = edits.Select(branch => (Last: branch.Max(static row => row.Site.Item), Branch: tree.Paths.Index(branch.Key)))
           from capacity in Fault.Unless(!extend || growth.Sum(row => long.Max(0, 1L + row.Last - (row.Branch < 0 ? 0 : tree.Twigs[row.Branch].LeafCount)))
               <= int.MaxValue - (long)tree.LeafCount, RhinoReason.OutOfRange, tree.LeafCount)
           let added = edits.Select(static branch => branch.Key).Where(path => extend && !tree.Paths.Exists(path)).ToArray()
           select edits.Count is 0 ? tree : Replaced(tree, added, edits);

    private static Tree<T> Replaced<T>(Tree<T> tree, Grasshopper2.Data.Path[] added, ILookup<Grasshopper2.Data.Path, (Site Site, Pear<T>? Pear)> edits) where T : notnull {
        Twig<T> Apply(Grasshopper2.Data.Path path, Twig<T> twig)
            => edits.Contains(path) ? Replaced(twig, edits[path].ToDictionary(static edit => edit.Site.Item, static edit => edit.Pear)) : twig;

        IEnumerable<Twig<T>> kept = tree.Paths.Zip(tree.AllTwigs, Apply);
        return added.Length is 0 ? Garden.TreeFromTwigs(tree.Paths, kept.ToArray())
            : Garden.TreeFromTwigs(Paths.FromUnsorted(tree.Paths.Concat(added), kept.Concat(added.Select(path => Apply(path, Garden.TwigEmpty<T>()))),
                out Twig<T>[] sorted), sorted);
    }

    private static Twig<T> Replaced<T>(Twig<T> twig, Dictionary<int, Pear<T>?> edits) where T : notnull
        => (Count: int.Max(twig.LeafCount, edits.Keys.Max() + 1), Blank: twig.ItemCount is 0 && edits.Values.All(static pear => pear is null)) switch {
            { Blank: true } shape => Garden.TwigNulls<T>(shape.Count),
            var shape => Garden.TwigFromPears(Enumerable.Range(0, shape.Count).Select(item => edits.TryGetValue(item, out Pear<T>? pear)
                ? pear
                : item < twig.LeafCount ? twig[item] : null)),
        };

    private static Fin<Twig<TOut>> MapTwig<TIn, TOut>(ITwig twig, IEnumerable<TIn?> pears, Func<int, TIn, Fin<Pear<TOut>>> map, CancellationToken cancellationToken)
        where TIn : class, IPear where TOut : notnull
        => cancellationToken.IsCancellationRequested ? Errors.Cancelled : twig.ItemCount is 0 ? Garden.TwigNulls<TOut>(twig.LeafCount)
            : Mapped(pears, map, cancellationToken).Map(static held => Garden.TwigFromPears(held));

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
