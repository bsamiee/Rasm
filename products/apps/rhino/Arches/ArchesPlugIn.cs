using System.Runtime.CompilerServices;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.PlugIns;

namespace Arches;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class ArchesPlugIn : IDefined<PlugInDefinition> {
    internal static TimeProvider Clock { get; } = TimeProvider.System;

    // --- [WIDGET]

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<HashMap<Guid, Seq<Guid>>>> s_drafted = [];

    private static IO<Unit> ShowDraft(RhinoDoc doc, Guid owner, Option<ArchState> draft) {
        Atom<HashMap<Guid, Seq<Guid>>> drafted = s_drafted.GetValue(doc, static _ => Atom(HashMap<Guid, Seq<Guid>>()));
        return drafted.ValueIO.Bind(held => (draft.IsSome, held.ContainsKey(owner)) switch {
            (true, false) => new ObjectTarget.Selected(GripTargets.Owners).In(doc)
                .Map(static found => found.Filter(static selected => Arch.Definition.State(selected).IsSucc).Map(static selected => selected.Id).Strict())
                .Bind(owners => drafted.SwapIO(pending => pending.AddOrUpdate(owner, owners))).Map(unit),
            (false, true) => drafted.SwapIO(pending => pending.Remove(owner)).Map(unit),
            _ => unitIO,
        });
    }

    private static IO<Unit> RetainLooks(RhinoDoc doc) {
        Atom<HashMap<Guid, Seq<Guid>>> drafted = s_drafted.GetValue(doc, static _ => Atom(HashMap<Guid, Seq<Guid>>()));
        Atom<HashSet<Guid>> pinned = ArchState.Pinned(doc);
        return from looks in atomIO(Seq<ObjectLook>())
               let read = IO.lift(() => ReadLooks(toHashSet(toSeq(drafted.Value.Values).Flatten()), pinned.Value)).Bind(next =>
                   looks.SwapMaybeIO(prior => prior == next ? None : Some(next))).Map(unit)
               from watched in (HostEvent.Of(drafted).Signal() + HostEvent.Of(pinned).Signal() + RhinoAppearance.Changed)
                   .PerTurn().Within(_ => read)
               from readied in read
               from enabled in new ViewConduit {
                   Binding = new ConduitBinding.Bound(doc, [new ViewportSet.Every(ViewTypeFilter.All, Details: true)]),
                   Looks = Some(looks),
               }.Enable(new Redraw.AllViews(Deferred: true))
               select unit;
    }

    private static Seq<ObjectLook> ReadLooks(HashSet<Guid> draft, HashSet<Guid> thrust)
        => Styled(toSeq(draft), new LookEffect.Hidden()) + Styled(toSeq(thrust.Filter(id => !draft.Contains(id))),
            new LookEffect.Wireframe(AppearanceSettings.GridThickLineColor) {
                FaceOpacity = Fraction.Create(0.10f),
                Lines = WireframeLines.Edges | WireframeLines.Boundary | WireframeLines.NonManifold,
            });

    private static Seq<ObjectLook> Styled(Seq<Guid> owners, LookEffect effect)
        => owners.IsEmpty ? [] : [new ObjectLook(new ObjectScope { Objects = owners, Selection = SelectionFilter.SelectedIncludingSubobjects }, [effect])];

    // --- [TOOLBAR]

    internal static IconResource Icon(string name) => new IconResource.Embedded(typeof(ArchesPlugIn).Assembly, $"{name}.svg");

    private static Seq<CommandItem<Macro>> Items(ArchFamily family)
        => (PropertyItems.Of(ArchPlacement.Definitions[family], ArchPlacement.Type) with {
            Arrangement = ItemArrangement.FlyoutUnderCommand,
            Stops = family.Types,
            Alternate = [ArchPlacement.BothSides.To(value: true)],
            AlternateHelp = static (shown, effects) => string.Join(", ", shown.Caption.Cons(effects)),
            Presented = static type => new(type.Key) { Caption = type.Title, Help = type.Help, Icon = Icon(type.Key) },
            Whole = ArchPlacement.Definitions[family].Presentation,
        }).Groups.Flatten();

    // --- [PLUG_IN]

    private static readonly Presentation s_title = new(nameof(Arches));

    private static readonly Seq<CommandDefinition> s_actions = [ArchEditing.Edit, WallOpening.Definition, ArchEditing.Stones];

    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Commands = toSeq(ArchFamily.Items).Map(static family => ArchPlacement.Definitions[family]) + s_actions,
        Load = [
            ArchParts.Definition.Show(new WidgetSource<ArchState>.Following(
                static owner => Arch.Definition.State(owner).IsSucc,
                static (doc, id) => new WidgetSource<ArchState>.State(ArchState.Selected(doc, Some(id)), new WidgetHost.Overlay { Document = Some(doc), Owner = Some(id) }) {
                    Presence = IO.pure(WidgetPresence.Shown with { Waits = true }),
                    InspectionKey = Some(Eto.Forms.Keys.D),
                    Drafted = Some<Func<Option<ArchState>, IO<Unit>>>(held => ShowDraft(doc, id, held)),
                })).Map(unit),
            DocumentEvents.Each(static doc => ArchMenu.FollowWalls(doc) >> RetainLooks(doc)),
        ],
        Toolbars = new RuiFile {
            Toolbars = [new ToolbarDefinition(s_title, [
                .. ArchFamily.Items.GroupBy(static family => family.Group).OrderBy(static group => group.Key).Select(static group => toSeq(group).Bind(Items).Strict()),
                s_actions.Map<CommandItem<Macro>>(static action => action.Item),
            ])],
        },
    };
}
