using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Conversion;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ParameterBinding(Option<IParameter> Parameter, Access Access, Option<Site> Site, ITree Persistent) {
    internal static Site FirstSite { get; } = new(Paths.Zero[0], 0);
    private static readonly ParameterBinding s_setting = new(None, Access.Item, Some(FirstSite), Garden.ITreeEmpty());

    private Option<ITree> Solved { get; } = Parameter.Bind(static held => Optional(held.State?.Data?.Tree()));
    private Option<IParameter> Store { get; init; }
    internal Option<MetaData> Meta { get; init; }

    private ITree Shown => Stored ? Persistent : Solved.IfNone(Persistent);
    internal bool Local => Site.IsSome && (Parameter.IsNone || Stored);
    private bool Stored => Parameter.Exists(own => Store.Exists(held => ReferenceEquals(held, own)));
    internal bool Locked => Parameter.IsSome && Store.IsNone;

    internal object? Data
        => Site.ToSeq() is [var at] ? Access switch {
            Access.Item => Shown.IsCoincidentWith(at) ? Shown.Pears[at] : null,
            Access.Twig => Shown.Paths.Exists(at.Path) ? Shown.Twigs[at.Path] : Garden.ITwigEmpty(),
            Access.Tree => Shown,
        } : null;

    private bool IsReferenced
        => Data switch {
            IPear pear => pear.Meta.HasReferenceId(),
            ITwig twig => twig.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            ITree tree => tree.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            _ => false,
        };

    internal bool Missing => Data is null && Site.Exists(at => at.Item is not 0 && !Shown.IsCoincidentWith(at));

    // --- [READING]

    internal static ParameterBinding Of(IParameter parameter, Access access, Option<Site> site, bool locked = false) {
        Option<IParameter> store = locked ? None : Origin(parameter).Filter(held => ReferenceEquals(held, parameter) || site.Exists(at => access switch {
            Access.Item => held.PersistentDataWeak.IsCoincidentWith(at),
            Access.Twig => held.PersistentDataWeak.Paths.Exists(at.Path),
            Access.Tree => true,
        }));
        ParameterBinding held = new(Some(parameter), access, site, store.IfNone(parameter).PersistentDataWeak ?? Garden.ITreeEmpty()) { Store = store };
        return store.IsSome && held.IsReferenced ? held with { Store = None, Persistent = parameter.PersistentDataWeak ?? Garden.ITreeEmpty() } : held;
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
            (IPear captured, IPear observed) => Garden.PearEquality(captured, observed, includeMetaData: true),
            _ => ReferenceEquals(actual, held),
        };

    internal Option<Color> Colour(HashMap<Guid, Color> overrides) => Parameter.Bind(held => overrides.Find(held.InstanceId));

    // --- [STORAGE]

    internal static bool Compact(StateShape shape)
        => shape is StateShape.Sequence { Element: not (StateShape.Maybe or StateShape.Sequence { Element: StateShape.Maybe }) }
            && Slot.Element(shape.Type).IsNone;

    private static Option<IParameter> Origin(IParameter input)
        => input switch {
            _ when !input.IsDriven() => Some(input), { Inputs.Count: 1, Document: { } document } and not IDeclaredParameter { HandlesCollection: true } when !input.IsModified
                                                         && WireGraph.Ends(document, input.Inputs) is [var source] && source is NumberSliderObject or { Attributes: FloatingParameterAttributes }
                                                         && !source.IsDriven() && source is not IDeclaredParameter { HandlesCollection: true }
                                                         && (source.PersistentDataWeak.Type == input.PersistentDataWeak.Type || Numeric(source.PersistentDataWeak.Type, input.PersistentDataWeak.Type)) => Some(source),
            _ => None,
        };

    private static bool Numeric(Type source, Type target) {
        static bool Number(Type type) => !type.IsEnum && Type.GetTypeCode(type) is >= TypeCode.SByte and <= TypeCode.Decimal;
        return Number(source) && Number(target);
    }

    internal Fin<DocumentEdit> Written(Seq<(Site Site, ITree Data, int Leaf)> edits, StateShape shape, Guid gesture = default, CancellationToken cancellationToken = default)
        => from store in Store.ToFin(Fault.Of(RhinoReason.Unwritable, Parameter.Map(static held => held.InstanceId)))
           let preserve = shape is StateShape.Maybe || Slot.Element(shape.Type).IsNone
           let compact = Compact(shape)
           from tree in edits.FoldM(Persistent, (tree, edit) => Fitted(edit.Data, Persistent.Type, cancellationToken)
               .Map(data => tree.WithData(edit.Site, Access, data, preserve, compact, edit.Leaf))).As()
           select DocumentEdit.SetData(store, tree, Some(Persistent), gesture);

    private static Fin<ITree> Fitted(ITree data, Type stored, CancellationToken cancellationToken)
        => data.Type == stored || !Numeric(data.Type, stored) ? Fin.Succ(data)
            : data.MapPears((site, pear) => ConversionServer.ConvertPear(pear, stored, out IPear number) ? Fin.Succ(number) : Fault.Of(RhinoReason.Mismatched, (site, pear.Type, stored)), cancellationToken);

    // --- [VALIDITY]

    internal bool Same(ParameterBinding other)
        => Parameter == other.Parameter && ReferenceEquals(Persistent, other.Persistent) && Site == other.Site && Store == other.Store
            && Access == other.Access && Meta.IsSome == other.Meta.IsSome && MetaData.Equals(Meta.ValueUnsafe(), other.Meta.ValueUnsafe());

    internal bool Captured(Func<IParameter, ITree?> tree)
        => Parameter.ForAll(parameter => Solved.Match(
            Some: held => ReferenceEquals(held, tree(parameter)),
            None: () => tree(parameter) is null or { PathCount: 0 }));

    internal bool Attached(Component owner)
        => Parameter.ForAll(parameter => owner.Parameters.IndexOfInput(parameter) >= 0 && ReferenceEquals(Store.IfNone(parameter).PersistentDataWeak, Persistent))
            && Captured(static parameter => parameter.State?.Data?.Tree());

    internal bool Writable(Component owner) => Site.IsSome && !Locked && Attached(owner) && Parameter.ForAll(parameter => Origin(parameter) == Store);
}
