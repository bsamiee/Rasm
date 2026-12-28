using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WidgetBinding(
    Option<AbstractParameter> Parameter, Access Access, Option<Site> Site, ITree Persistent, bool Driven, Option<MetaData> Meta) {
    internal static readonly Site FirstSite = new(Paths.Zero[0], 0);
    private static readonly WidgetBinding s_setting = new(None, Access.Item, Some(FirstSite), Garden.ITreeEmpty(), Driven: false, None);

    private Option<ITree> SourceTree { get; } = Parameter.Bind(static held => Optional(held.State.Data?.Tree()));
    internal bool Local => Site.IsSome && !Driven;

    internal Option<Color> Colour(HashMap<Guid, Color> overrides) => Parameter.Bind(held => overrides.Find(held.InstanceId));

    // --- [READING]

    internal static Fin<Option<WidgetBinding>> Of(Solving solving, Port port)
        => port.Placement switch {
            Placement.Panel => Some(s_setting),
            Placement.Pinned or Placement.Repeated => Option<WidgetBinding>.None,
            Placement.Wired or Placement.Optional or Placement.Viewport => Located(solving, port).Map(static held => Some(held)),
        };

    private static Fin<WidgetBinding> Located(Solving solving, Port port)
        => from index in solving.Layout.Located(port, Side.Input)
           from parameter in Conversions.Cast<AbstractParameter>(solving.Layout.Inputs[index], port.Key)
           from available in parameter.State.RelevantId > solving.Access.Solution.Id ? Fin.Fail<Unit>(Errors.Cancelled) : unit
           let persistent = parameter.PersistentDataWeak
           let tree = Optional(parameter.State.Data?.Tree())
           let coverage = solving.Access.CoverageIn(index)
           let covered = tree.Filter(held => Coverage.IsValidCoverage(coverage, held))
           let actual = Covered(solving.Access, index)
           from coincident in Fault.Unless(covered.ForAll(held => Coincides(actual, held.GetCoverage(coverage))), RhinoReason.Mismatched, port.Key)
           select new WidgetBinding(parameter, coverage.Access,
               covered.Map(held => coverage.Access is Access.Tree ? FirstSite : new Site(held.Paths[coverage.TwigIndex], int.Max(0, coverage.ItemIndex)))
                   || Conversions.Present(tree.ForAll(static held => held.PathCount is 0), FirstSite),
               persistent, parameter.IsDriven() || !port.Wire.CanInitialize || IsReferenced(actual), Optional((actual as IPear)?.Meta));

    private static object? Covered(IDataAccess access, int index)
        => access.AccessIn(index) switch {
            Access.Item => access.GetIPear(index, out IPear pear) ? pear : null,
            Access.Twig => access.GetITwig(index, out ITwig twig) ? twig : null,
            Access.Tree => access.GetITree(index, out ITree tree) ? tree : null,
        };

    private static bool Coincides(object? actual, object? held)
        => (actual, held) switch {
            (IPear captured, IPear observed) => Equals(captured.Item, observed.Item) && Equals(captured.Meta, observed.Meta),
            _ => ReferenceEquals(actual, held),
        };

    private static bool IsReferenced(object? actual)
        => actual switch {
            IPear pear => pear.Meta.HasReferenceId(),
            ITwig twig => twig.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            ITree tree => tree.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            _ => false,
        };

    // --- [VALIDITY]

    internal bool Same(WidgetBinding other)
        => Parameter == other.Parameter && ReferenceEquals(Persistent, other.Persistent) && Site == other.Site && Driven == other.Driven && Meta == other.Meta;

    internal bool Captured(Func<AbstractParameter, ITree?> tree)
        => Parameter.ForAll(parameter => SourceTree.Match(
            Some: held => ReferenceEquals(held, tree(parameter)),
            None: () => tree(parameter) is null or { PathCount: 0 }));

    internal bool Attached(Component owner)
        => Parameter.ForAll(parameter => owner.Parameters.IndexOfInput(parameter) >= 0 && ReferenceEquals(parameter.PersistentDataWeak, Persistent))
            && Captured(static parameter => parameter.State.Data?.Tree());

    internal bool Writable(Component owner) => Local && Parameter.ForAll(static parameter => !parameter.IsDriven()) && Attached(owner);
}
