using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Data.Rules;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Data;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Metadata {
    extension(MetaName name) {
        public Option<T> Read<T>(MetaData? meta)
            => meta?[name].IntendedData switch {
                T value => value,
                IPear { Item: T value } => value,
                _ => None,
            };

        public Fin<MetaData> Write<T>(MetaData meta, T value)
            => MetaValue.TryCreate(value, out MetaValue entry, out string failure)
                ? MetaData.Merge(MergeBehaviour.Overwrite, meta, new MetaData((name, entry)))
                : Fault.Of(RhinoReason.Declined, name.ToString(), inner: Error.New(failure));
    }
}

public static class Trees {
    extension<T>(Tree<T> tree) {
        public Tree<T> Matching(SiteRule rule) {
            Seq<(Grasshopper2.Data.Path Path, int Index)> matched = toSeq(tree.Paths.Forwards)
                .Map(static (path, index) => (Path: path, Index: index))
                .Filter(row => rule.IsMatch(row.Path)).Strict();
            return Garden.TreeFromTwigs(new Paths(matched.Map(static row => row.Path)), matched.Map(row => {
                Twig<T> twig = tree.Twigs[row.Index];
                return rule.HasItemRule ? Garden.TwigFromPears(twig.Pears.Where((_, index) => rule.IsMatch(index))) : twig;
            }));
        }

        public Fin<Tree<T>> Matching(string siteRule)
            => SiteRule.TryParse(siteRule, out string message) is { } rule
                ? tree.Matching(rule)
                : Fault.Of(RhinoReason.Unreadable, siteRule, inner: Optional(message).Map(static text => Error.New(text)));
    }
}
