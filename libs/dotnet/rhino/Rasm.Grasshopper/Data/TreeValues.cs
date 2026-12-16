using Grasshopper2.Data;
using Grasshopper2.Data.Rules;
using Grasshopper2.Parallel;
using Rasm.RhinoCommon.Documents;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union Sites(SiteRule, string) {
    internal readonly Fin<SiteRule> Rule
        => this switch {
            SiteRule rule => rule,
            string text => Optional(SiteRule.TryParse(text, out string message))
                .ToFin(Fault.Of(RhinoReason.Unreadable, text, inner: Optional(message).Map(static reason => Error.New(reason)))),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TreeValues {
    extension<T>(Tree<T> tree) where T : notnull {
        public Fin<Tree<T>> Matching(Sites sites)
            => from rule in sites.Rule
               let matched = toSeq(tree.Paths.Forwards)
                   .Map(static (path, index) => (Path: path, Index: index))
                   .Filter(row => rule.IsMatch(row.Path))
                   .Strict()
               select Garden.TreeFromTwigs(new Paths(matched.Map(static row => row.Path)), matched.Map(row => rule.HasItemRule
                   ? Garden.TwigFromPears(tree.Twigs[row.Index].Pears.Where((_, item) => rule.IsMatch(item)))
                   : tree.Twigs[row.Index]));

        public IO<Tree<TOut>> Each<TOut>(Func<T, IO<TOut>> body) where TOut : notnull
            => IO.lift(environment => {
                Seq<int> counts = toSeq(tree.AllTwigs).Map(static twig => twig.LeafCount).Strict();
                Seq<Pear<T>?> pears = toSeq(tree.AllPears).Strict();
                Fin<Pear<TOut>?>[] made = new Fin<Pear<TOut>?>[pears.Count];
                ParallelBudget.For(0, pears.Count, environment.Token, index => made[index] = pears[index] switch {
                    { Item: var item, Meta: var meta } => body(item).Map(value => (Pear<TOut>?)Garden.Pear(value, meta)).RunSafe(environment),
                    null => Fin.Succ<Pear<TOut>?>(value: null),
                });
                return toSeq(made)
                    .Traverse(static held => held)
                    .As()
                    .Map(done => Garden.TreeFromTwigs(tree.Paths, counts
                        .Zip(counts.Scan(0, static (start, count) => start + count))
                        .Map(slice => Garden.TwigFromPears(done.Skip(slice.Second).Take(slice.First)))));
            });

        public IO<Tree<T>> Modified(Func<Modifiers, Modifiers> modifiers) => IO.lift(environment => modifiers(Modifiers.Empty).Apply(tree, environment.Token));
    }
}
