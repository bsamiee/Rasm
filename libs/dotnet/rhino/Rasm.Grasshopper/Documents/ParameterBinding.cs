using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Conversion;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

[System.ComponentModel.Description("What a parameter shows at one site, and the stored data an edit of it lands in")]
internal sealed record ParameterBinding(Option<IParameter> Parameter, Access Access, Option<Site> Site, ITree Persistent) {
    internal static readonly Site FirstSite = new(Paths.Zero[0], 0);
    private static readonly ParameterBinding s_setting = new(None, Access.Item, Some(FirstSite), Garden.ITreeEmpty());

    private Option<ITree> Solved { get; } = Parameter.Bind(static held => Optional(held.State?.Data?.Tree()));
    private Option<IParameter> Store { get; init; }
    internal Option<MetaData> Meta { get; init; }

    // --- [READING]

    internal static ParameterBinding Of(IParameter parameter, Access access, Option<Site> site, bool locked = false) {
        Option<IParameter> store = locked ? None
            : Origin(parameter).Filter(held => ReferenceEquals(held, parameter) || site.Exists(held.PersistentDataWeak.IsCoincidentWith));
        ParameterBinding held = new(Some(parameter), access, site, store.IfNone(parameter).PersistentDataWeak ?? Garden.ITreeEmpty()) { Store = store };
        return store.IsSome && held.IsReferenced ? Of(parameter, access, site, locked: true) : held;
    }

    internal static ParameterBinding Of(IParameter parameter, Side side, Access access, Option<Site> focus) {
        bool output = side is Side.Output;
        ITree shown = (output || parameter.IsDriven() ? parameter.State?.Data?.Tree() : null) ?? parameter.PersistentDataWeak ?? Garden.ITreeEmpty();
        return Of(parameter, access, Some(focus.IfNone(() => shown.FirstSite(access))), locked: output);
    }

    internal static Fin<Option<ParameterBinding>> Of(Solving solving, Port port)
        => port.Placement switch {
            Placement.Panel => Some(s_setting),
            Placement.Pinned or Placement.Repeated => Option<ParameterBinding>.None,
            Placement.Wired or Placement.Optional or Placement.Viewport => Located(solving, port).Map(static held => Some(held)),
        };

    private static Fin<ParameterBinding> Located(Solving solving, Port port)
        => from index in solving.Layout.Located(port, Side.Input)
           from parameter in Conversions.Cast<AbstractParameter>(solving.Layout.Inputs[index], port.Key)
           from available in parameter.State.RelevantId > solving.Access.Solution.Id ? Fin.Fail<Unit>(Errors.Cancelled) : unit
           let tree = Optional(parameter.State.Data?.Tree())
           let coverage = solving.Access.CoverageIn(index)
           let covered = tree.Filter(held => Coverage.IsValidCoverage(coverage, held))
           let actual = IterationInputs.Held(solving.Access, index)
           from coincident in Fault.Unless(covered.ForAll(held => Coincides(actual, held.GetCoverage(coverage))), RhinoReason.Mismatched, port.Key)
           select Of(parameter, coverage.Access,
               covered.Map(held => coverage.Access is Access.Tree ? FirstSite : new Site(held.Paths[coverage.TwigIndex], int.Max(0, coverage.ItemIndex)))
                   || Conversions.Present(tree.ForAll(static held => held.PathCount is 0), FirstSite), locked: !port.Codec.CanInitialize) with {
               Meta = Optional((actual as IPear)?.Meta),
           };

    private static bool Coincides(object? actual, object? held)
        => (actual, held) switch {
            (IPear captured, IPear observed) => Equals(captured.Item, observed.Item) && Equals(captured.Meta, observed.Meta),
            _ => ReferenceEquals(actual, held),
        };

    private ITree Shown => Stored ? Persistent : Solved.IfNone(Persistent);

    internal object? Data
        => Site.ToSeq() is [var at] ? Access switch {
            Access.Item => Shown.IsCoincidentWith(at) ? Shown.Pears[at] : null,
            Access.Twig => Shown.Paths.Exists(at.Path) ? Shown.Twigs[at.Path] : Garden.ITwigEmpty(),
            Access.Tree => Shown,
        } : null;

    internal Option<Color> Colour(HashMap<Guid, Color> overrides) => Parameter.Bind(held => overrides.Find(held.InstanceId));

    // --- [STORAGE]

    [System.ComponentModel.Description("An input keeps its own data, or follows the slider or the parameter that is its only source")]
    private static Option<IParameter> Origin(IParameter input)
        => !input.IsDriven() ? Some(input)
            : input is { Inputs.Count: 1, Document: { } document } && !input.IsModified && WireGraph.Ends(document, input.Inputs) is [var source]
                && source is NumberSliderObject or { Attributes: FloatingParameterAttributes } && !source.IsDriven()
                && (source.PersistentDataWeak.Type == input.PersistentDataWeak.Type || (IsNumber(source.PersistentDataWeak.Type) && IsNumber(input.PersistentDataWeak.Type)))
                ? Some(source) : None;

    private static bool IsNumber(Type type) => !type.IsEnum && Type.GetTypeCode(type) is >= TypeCode.SByte and <= TypeCode.Decimal;

    [System.ComponentModel.Description("Whether the parameter keeps the data itself, which a pose of the component can then animate")]
    internal bool Local => Site.IsSome && (Parameter.IsNone || Stored);

    private bool Stored => Parameter.Exists(own => Store.Exists(held => ReferenceEquals(held, own)));

    internal bool Locked => Parameter.IsSome && Store.IsNone;

    private bool IsReferenced
        => Data switch {
            IPear pear => pear.Meta.HasReferenceId(),
            ITwig twig => twig.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            ITree tree => tree.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            _ => false,
        };

    internal bool Missing => Data is null && Site.Exists(at => at.Item is not 0 && !Shown.IsCoincidentWith(at));

    internal Fin<DocumentEdit> Written(Seq<(Site Site, ITree Data, int Leaf, bool Preserve)> edits, bool compact, Guid gesture = default, CancellationToken cancellationToken = default)
        => from store in Store.ToFin(Fault.Of(RhinoReason.Unwritable, Parameter.Map(static held => held.InstanceId)))
           from tree in edits.FoldM(Persistent, (tree, edit) => Fitted(edit.Data, tree.Type, cancellationToken)
               .Map(data => tree.WithData(edit.Site, Access, data, edit.Preserve, compact, edit.Leaf))).As()
           select DocumentEdit.SetData(store, tree, Some(Persistent), gesture);

    private static Fin<ITree> Fitted(ITree data, Type stored, CancellationToken cancellationToken)
        => data.Type == stored || !IsNumber(data.Type) || !IsNumber(stored) ? Fin.Succ(data)
            : data.MapPears((site, pear) => ConversionServer.ConvertPear(pear, stored, out IPear number) ? Fin.Succ(number) : Fault.Of(RhinoReason.Mismatched, (site, pear.Type, stored)), cancellationToken);

    // --- [VALIDITY]

    internal bool Same(ParameterBinding other)
        => Parameter == other.Parameter && ReferenceEquals(Persistent, other.Persistent) && Site == other.Site && Store == other.Store && Meta == other.Meta;

    internal bool Captured(Func<IParameter, ITree?> tree)
        => Parameter.ForAll(parameter => Solved.Match(
            Some: held => ReferenceEquals(held, tree(parameter)),
            None: () => tree(parameter) is null or { PathCount: 0 }));

    internal bool Attached(Component owner)
        => Parameter.ForAll(parameter => owner.Parameters.IndexOfInput(parameter) >= 0 && ReferenceEquals(Store.IfNone(parameter).PersistentDataWeak, Persistent))
            && Captured(static parameter => parameter.State?.Data?.Tree());

    internal bool Writable(Component owner) => Site.IsSome && !Locked && Attached(owner) && Parameter.ForAll(parameter => Origin(parameter) == Store);
}
