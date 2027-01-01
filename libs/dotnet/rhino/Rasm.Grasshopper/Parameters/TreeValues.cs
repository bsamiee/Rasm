using System.Collections.Generic;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Data.Rules;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using Rasm.RhinoCommon;
using SuperLinq;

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
            return SiteRule.TryParse(text, out string message) is { } rule
                ? rule : Fault.Of(RhinoReason.Unreadable, text, inner: Optional(message).Map(static reason => Error.New(reason)));
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TreeValues {

    // --- [TREES]

    extension(IParameter parameter) {
        public Fin<Tree<T>> Solved<T>(CancellationToken cancellationToken = default) where T : notnull
            => cancellationToken.IsCancellationRequested ? Errors.Cancelled
                : parameter.State?.Data?.Tree() switch {
                    Tree<T> typed => typed,
                    null => Fault.Of(RhinoReason.Missing, parameter.InstanceId),
                    var tree => Try.lift(() => tree.MapPears((site, pear) => (pear as Pear<T> ?? pear.ToType<T>()) is { } value
                        ? Fin.Succ(value) : Fault.Of(RhinoReason.Mismatched, (parameter.InstanceId, site, pear.Type, typeof(T))), cancellationToken)).Run(),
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
                    : Calls.Each(toSeq(twig.Pears).Map((pear, index) => pear is not null
                        ? IO.pure(pear).Bind(value => body(new Site(path, index), value)).Map(static Pear<TOut>? (held) => held)
                        : IO.pure<Pear<TOut>?>(value: null))).Map(static pears => Garden.TwigFromPears(pears));

            return Calls.Each(toSeq(tree.Paths.Zip(tree.AllTwigs, Branch))).Map(branches => Garden.TreeFromTwigs(tree.Paths, branches));
        }

        public Fin<Tree<TOut>> MapPears<TOut>(Func<Site, Pear<T>, Fin<Pear<TOut>>> map, CancellationToken cancellationToken = default) where TOut : notnull
            => ((ITree)tree).MapPears((site, pear) => map(site, (Pear<T>)pear), cancellationToken);

        public Fin<Tree<TOut>> MapItems<TOut>(Func<T, Fin<TOut>> map, CancellationToken cancellationToken = default) where TOut : notnull
            => tree.MapPears((_, pear) => map(pear.Item).Map(value => Garden.Pear(value, pear.Meta)), cancellationToken);

        public Fin<Tree<T>> EditSites(IEnumerable<(Site Site, Pear<T>? Pear)> changes)
            => Edited(tree, changes, extend: false);

        public Fin<Tree<T>> UpsertSites(IEnumerable<(Site Site, Pear<T>? Pear)> changes)
            => Edited(tree, changes, extend: true);

        public IO<Tree<T>> Modified(Func<Modifiers, Modifiers> modifiers) => IO.lift(environment => modifiers(Modifiers.Empty).Apply(tree, environment.Token));

        public IO<(Tree<T> Values, Seq<Leaf<T>> Invalid)> Nullified()
            => tree.Modified(static modifiers => modifiers.WithInvalidItemNullification()).Map(values => (values, toSeq(
                from index in Enumerable.Range(0, tree.PathCount)
                let prior = tree.Twigs[index]
                let current = values.Twigs[index]
                where prior.NullCount != current.NullCount
                from item in Enumerable.Range(0, prior.LeafCount)
                where current.NullAt(item) && !prior.NullAt(item)
                select new Leaf<T>(prior[item], new Site(tree.Paths[index], item))).Strict()));
    }

    extension(ITree tree) {
        internal Site FirstSite(Access access)
            => access is Access.Item && tree.LeafCount > 0
                ? tree.Paths.Zip(tree.AllTwigs).Where(row => tree.ItemCount is 0 ? row.Second.LeafCount > 0 : row.Second.ItemCount > 0)
                    .Select(static row => new Site(row.First, row.Second.ItemCount is 0 ? 0 : row.Second.GetNonNullIndex(0))).First()
                : new Site(tree.Paths.First ?? Grasshopper2.Data.Path.Zero, 0);

        internal ITree WithPear(Site site, IPear? pear, bool preserve)
            => tree.IsCoincidentWith(site)
                ? tree.WithSite(site, preserve ? pear?.MergeMetaData(tree.Pears[site]?.Meta, MergeBehaviour.Keep) : pear)
                : pear is null ? tree : tree.WithBranch(site.Path, twig => Garden.ITwigFromPears(twig.Pears.Pad(site.Item).Append(pear)));

        internal ITree WithData(Site site, Access access, ITree data, bool preserve, bool compact, int leaf)
            => access switch {
                Access.Item => tree.WithPear(site, leaf < data.LeafCount ? data.Pears[leaf] : null, preserve),
                Access.Twig => tree.WithBranch(site.Path, prior => {
                    ITwig next = data.PathCount > 0 ? data.Twigs[0] : Garden.ITwigEmpty();
                    return preserve ? prior.WithValues(next, compact) : next;
                }),
                Access.Tree when preserve && tree.PathCount > 0 => Garden.ITreeFromITwigs(Resized(tree.Paths, data.PathCount),
                    data.AllTwigs.Select((next, index) => index < tree.PathCount ? tree.Twigs[index].WithValues(next, compact) : next).ToArray()),
                Access.Tree => data,
            };

        private ITree WithBranch(Grasshopper2.Data.Path path, Func<ITwig, ITwig> edit)
            => tree.Paths.Index(path) is >= 0 and var index
                ? Garden.ITreeFromITwigs(tree.Paths, tree.AllTwigs.Replace(index, edit(tree.Twigs[index])).ToArray())
                : Garden.MergeITrees(tree, Garden.ITreeFromITwigs(new Paths(path), [edit(Garden.ITwigEmpty())]));

        public Fin<Tree<T>> MapPears<T>(Func<Site, IPear, Fin<Pear<T>>> map, CancellationToken cancellationToken = default) where T : notnull
            => Traversed(tree.Paths.Forwards, (path, index) => tree.Twigs[index].MapPears((item, pear) => map(new Site(path, item), pear), cancellationToken),
                cancellationToken).Map(twigs => Garden.TreeFromTwigs(tree.Paths, twigs));

        public Fin<ITree> MapPears(Func<Site, IPear, Fin<IPear>> map, CancellationToken cancellationToken = default)
            => Traversed(tree.Paths.Forwards, (path, index) => tree.Twigs[index].MapPears((item, pear) => map(new Site(path, item), pear), cancellationToken),
                cancellationToken).Map(twigs => Garden.ITreeFromITwigs(tree.Paths, twigs));

        public Fin<ITree> Transformed(Transform transform, CancellationToken cancellationToken = default)
            => Fault.Unless(transform.IsValid, RhinoReason.Invalid, transform).Bind(_ => tree.MapPears((site, pear) =>
                Try.lift(() => TypeAssistantServer.Transform(pear, transform, out IPear moved) && moved is not null
                    ? Fin.Succ(moved)
                    : Fault.Of(RhinoReason.Declined, (site, pear.Type))).Run(), cancellationToken));

        public Fin<Tree<T>> Converted<T>(Merit maximum = Merit.Weird, CancellationToken cancellationToken = default) where T : notnull
            => cancellationToken.IsCancellationRequested ? Errors.Cancelled
                : tree is Tree<T> typed ? typed : tree.MapPears((site, pear) => pear.Converted<T>(site, maximum), cancellationToken);
    }

    // --- [ELEMENTS]

    extension<T>(Twig<T> twig) where T : notnull {
        public Fin<Twig<TOut>> MapPears<TOut>(Func<int, Pear<T>, Fin<Pear<TOut>>> map, CancellationToken cancellationToken = default) where TOut : notnull
            => MapTwig(twig, twig.Pears, map, Garden.TwigFromPears, Garden.TwigNulls<TOut>, cancellationToken);
    }

    extension(ITwig twig) {
        private ITwig WithValues(ITwig values, bool compact) {
            IPear? Merge(IPear? pear, int index) => index < twig.LeafCount ? pear?.MergeMetaData(twig.MetaAt(index), MergeBehaviour.Keep) : pear;
            return compact && twig.NullCount > 0
                ? Garden.ITwigFromPears(twig.NonNullIndices().Pad(values.LeafCount, index => index + twig.NullCount)
                    .Zip(values.Pears).ToArrayByIndex(int.Max(twig.LeafCount, values.LeafCount + twig.NullCount), static row => row.First, row => Merge(row.Second, row.First)))
                : twig.LeafCount == values.LeafCount ? values.MergeMetaData(twig, MergeBehaviour.Keep)
                : twig.MetaCount is 0 ? values : Garden.ITwigFromPears(values.Pears.Select(Merge).ToArray());
        }

        public Fin<Twig<T>> MapPears<T>(Func<int, IPear, Fin<Pear<T>>> map, CancellationToken cancellationToken = default) where T : notnull
            => MapTwig(twig, twig.Pears, map, Garden.TwigFromPears, Garden.TwigNulls<T>, cancellationToken);

        internal Fin<ITwig> MapPears(Func<int, IPear, Fin<IPear>> map, CancellationToken cancellationToken)
            => MapTwig(twig, twig.Pears, map, Garden.ITwigFromPears, Garden.TwigNulls<object>, cancellationToken);
    }

    extension(IPear pear) {
        public Fin<Pear<T>> Converted<T>(object? subject = null, Merit maximum = Merit.Weird) where T : notnull
            => pear is Pear<T> typed ? typed : ConversionServer.ConvertPear(pear, out Pear<T> converted, out Merit merit, out string explanation)
                && converted is not null && merit <= maximum
                    ? converted
                    : Fault.Of(RhinoReason.Mismatched, (subject, pear.Type, Target: typeof(T), merit),
                        inner: Optional(explanation).Map(static reason => Error.New(reason)));
    }

    // --- [SITES]

    private static Paths Resized(Paths paths, int count) {
        Grasshopper2.Data.Path last = paths[^1];
        return (count - paths.Count) switch {
            0 => paths,
            < 0 => new Paths(paths.Take(count)),
            var add when add <= int.MaxValue - last.LastElement => new Paths(paths.Concat(Paths.CreateConsecutive(add, last.Offset(last.Length - 1, 1), last.Length - 1))),
            var add => new Paths(paths.Concat(Paths.CreateConsecutive(add, last.AppendElement(0), last.Length))),
        };
    }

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
            { Pattern: { } pattern } => Some((branch.Path, branch.Twig.ItemCount is 0
                ? Garden.TwigNulls<T>(pattern.AsSpan().Count(matches)) : branch.Twig.RemovePattern(pattern, removal))),
            _ when branch.Whole == matches => Some((branch.Path, branch.Twig)),
            _ => None,
        }).Strict();
        return kept.Count == tree.PathCount && kept.Map(static row => row.Twig).SequenceEqual(tree.AllTwigs, ReferenceEqualityComparer.Instance)
            ? tree : Garden.TreeFromTwigs(new Paths(kept.Map(static row => row.Path)), kept.Map(static row => row.Twig));
    }

    private static Fin<Tree<T>> Edited<T>(Tree<T> tree, IEnumerable<(Site Site, Pear<T>? Pear)> changes, bool extend) where T : notnull
        => from rows in Conversions.Unique(toSeq(changes).Strict(), static row => row.Site)
           from valid in rows.Traverse(row => extend || tree.IsCoincidentWith(row.Site)
               ? Fault.Unless(row.Site.Item < System.Array.MaxLength, RhinoReason.OutOfRange, row.Site)
               : Fault.Of(tree.Paths.Exists(row.Site.Path) ? RhinoReason.OutOfRange : RhinoReason.Missing, row.Site)).As()
           let edits = rows.ToLookup(static row => row.Site.Path)
           let added = extend ? edits.Select(static branch => branch.Key).Where(path => !tree.Paths.Exists(path)).ToArray() : []
           select edits.Count is 0 ? tree : Replaced(tree, added, edits);

    private static Tree<T> Replaced<T>(Tree<T> tree, Grasshopper2.Data.Path[] added, ILookup<Grasshopper2.Data.Path, (Site Site, Pear<T>? Pear)> edits) where T : notnull {
        static Twig<T> Apply(Twig<T> twig, IEnumerable<(Site Site, Pear<T>? Pear)> changes) {
            int count = int.Max(twig.LeafCount, changes.Max(static row => row.Site.Item) + 1);
            return twig.ItemCount is 0 && changes.All(static row => row.Pear is null) ? Garden.TwigNulls<T>(count)
                : Garden.TwigFromPears(twig.Pears.Index().Concat(changes.Select(static row => (Index: row.Site.Item, Item: row.Pear)))
                    .ToArrayByIndex(count, static row => row.Index, static row => row.Item));
        }

        IEnumerable<Twig<T>> kept = tree.Paths.Zip(tree.AllTwigs, (path, twig) => edits.Contains(path) ? Apply(twig, edits[path]) : twig);
        return added.Length is 0 ? Garden.TreeFromTwigs(tree.Paths, kept.ToArray())
            : Garden.TreeFromTwigs(Paths.FromUnsorted(tree.Paths.Concat(added), kept.Concat(added.Select(path => Apply(Garden.TwigEmpty<T>(), edits[path]))),
                out Twig<T>[] sorted), sorted);
    }

    // --- [MAPPING]

    private static Fin<TTwig> MapTwig<TIn, TOut, TTwig>(ITwig twig, IEnumerable<TIn?> pears, Func<int, TIn, Fin<TOut>> map,
        Func<IEnumerable<TOut?>, TTwig> build, Func<int, TTwig> empty, CancellationToken token)
        where TIn : class, IPear where TOut : class, IPear
        => token.IsCancellationRequested ? Errors.Cancelled : twig.ItemCount is 0 ? empty(twig.LeafCount)
            : Traversed(pears, (pear, index) => pear is null ? Fin.Succ<TOut?>(value: null) : map(index, pear).Map(static TOut? (held) => held), token)
                .Map(held => build(held));

    private static Fin<Seq<TOut>> Traversed<TIn, TOut>(IEnumerable<TIn> items, Func<TIn, int, Fin<TOut>> map, CancellationToken token) {
        Fin<Seq<TOut>> result = Calls.Each(toSeq(items.TakeWhile(_ => !token.IsCancellationRequested)), map);
        return token.IsCancellationRequested ? Errors.Cancelled : result;
    }
}
