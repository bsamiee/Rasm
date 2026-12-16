using Grasshopper2.Data;
using Grasshopper2.Data.Rules;
using Rasm.RhinoCommon.Documents;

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
                Tree<Fin<TOut>> results = tree.ConvertItems(item => body(item).RunSafe(environment), token: environment.Token);
                return toSeq(results.NonNullItems)
                    .Traverse(static result => result.Map(static _ => unit))
                    .As()
                    .Map(_ => results.ConvertItems(static result => result.ThrowIfFail(), token: environment.Token));
            });

        public IO<Tree<T>> Modified(Func<Modifiers, Modifiers> modifiers) => IO.lift(environment => modifiers(Modifiers.Empty).Apply(tree, environment.Token));
    }
}
