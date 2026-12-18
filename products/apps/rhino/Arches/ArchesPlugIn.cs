using System.Drawing;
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
    // --- [WIDGET]

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<HashMap<Guid, Seq<Guid>>>> s_drafted = [];

    private static IO<Unit> ShowDraft(RhinoDoc doc, Guid owner, Option<ArchState> draft) {
        Atom<HashMap<Guid, Seq<Guid>>> drafted = s_drafted.GetValue(doc, static _ => Atom(HashMap<Guid, Seq<Guid>>()));
        return drafted.ValueIO.Bind(held => (draft.IsSome, held.ContainsKey(owner)) switch {
            (true, false) => new ObjectTarget.Selected(GripTargets.Owners).In(doc)
                .Map(static found => found.Filter(static selected => Arch.Definition.State(selected).IsSucc).Bind(Arch.Definition.ObjectIds).Strict())
                .Bind(owners => drafted.SwapIO(pending => pending.AddOrUpdate(owner, owners))).Map(unit),
            (false, true) => drafted.SwapIO(pending => pending.Remove(owner)).Map(unit),
            _ => unitIO,
        });
    }

    private static IO<Unit> RetainLooks(RhinoDoc doc) {
        Atom<HashMap<Guid, Seq<Guid>>> drafted = s_drafted.GetValue(doc, static _ => Atom(HashMap<Guid, Seq<Guid>>()));
        Atom<HashSet<Guid>> pinned = ArchState.Pinned(doc);
        return from looks in atomIO(Seq<ObjectLook>())
               let read = IO.lift(() => ReadLooks(doc, toHashSet(toSeq(drafted.Value.Values).Flatten()), pinned.Value)).Bind(next =>
                   looks.SwapMaybeIO(prior => prior == next ? None : Some(next))).Map(unit)
               from watched in (HostEvent.Of(drafted).Signal() + HostEvent.Of(pinned).Signal() + RhinoAppearance.Changed
                   + HostEvent.Of(Standing.Updated).Choose(_ => Conversions.Present(!pinned.Value.IsEmpty, unit))
                   + DocumentEvents.ObjectReplaced.In(doc).Signal() + DocumentEvents.SelectionChanged.In(doc).Signal())
                   .PerTurn().Within(_ => read)
               from readied in read
               from enabled in new ViewConduit {
                   Binding = new ConduitBinding.Bound(doc, [new ViewportSet.Every(ViewTypeFilter.All, Details: true)]),
                   Looks = Some(looks),
               }.Enable(new Redraw.AllViews(Deferred: true))
               select unit;
    }

    private static Seq<ObjectLook> ReadLooks(RhinoDoc doc, HashSet<Guid> draft, HashSet<Guid> thrust) {
        Color ground = AppearanceSettings.ViewportBackgroundColor;
        return Styled(toSeq(draft), new LookEffect.Hidden()) + toSeq(thrust.Filter(id => !draft.Contains(id))
            .Where(id => doc.Objects.FindId(id) is { } owner && owner.IsSelected(checkSubObjects: true) != 0)
            .GroupBy(ColorOf)).Bind(group => Styled(toSeq(group), new LookEffect.Wireframe(group.Key) {
                FaceOpacity = Fraction.Create(0.10f),
                Lines = WireframeLines.Edges | WireframeLines.Boundary | WireframeLines.NonManifold,
            })).Strict();

        Color ColorOf(Guid id) => Optional(doc.Objects.FindId(id)).Bind(owner => Arch.Definition.State(owner).ToOption())
            .Bind(arch => toSeq(arch.Stood.Choose(static bay => Standing.Known(bay).Bind(static result => result.ToOption()))
                .Map(static bay => bay.Limiting).OrderDescending()).Head)
            .Map(pressure => ThrustDrawing.WireColor(pressure, ground)).IfNone(AppearanceSettings.GridThickLineColor);
    }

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
        Commands = toSeq(ArchFamily.Items).Map(static family => ArchPlacement.Definitions[family]) + s_actions.Cons(ArchIncrements.Definition),
        Load = [
            ArchIncrements.Load,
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
                s_actions.Map<CommandItem<Macro>>(static action => action.Item).Cons(ArchIncrements.Item),
            ])],
        },
    };
}
