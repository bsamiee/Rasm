using Arches.Placement;
using Arches.Viewport;
using Arches.Walls;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Toolbars;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rhino;

namespace Arches;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal abstract class ArchesPlugIn : IDefined<PlugInDefinition> {
    private static readonly Seq<Seq<ArchFamily>> s_families = [
        [ArchFamily.Circular, ArchFamily.Horseshoe], [ArchFamily.Gothic, ArchFamily.Ogee],
        [ArchFamily.ThreeCentered, ArchFamily.FourCentered], [ArchFamily.Persian, ArchFamily.Kalil], [ArchFamily.Multifoil, ArchFamily.Catenary, ArchFamily.Flat],
    ];

    private static readonly Seq<CommandDefinition> s_actions = [ArchPanel.Definition.Open, ArchEditing.Thrust, WallOpening.Definition, ArchEditing.Stones, ArchDrawing.Definition];

    private static readonly CommandItem<Macro> s_edit = ArchPlacement.Definition.Item(MacroStep.Word(nameof(ArchEditing.Edit))) with {
        Presentation = new(nameof(ArchEditing.Edit)) { Help = "Edit arches by typing their values", Icon = Icon(nameof(ArchEditing.Edit)) },
    };

    private static readonly DocumentData<bool> s_holdsArches = new(DictionaryCodec.Json<bool>(nameof(Arches), version: 1), Default: false,
        static (doc, _) => ArchObjects.Definition.HasObjects(doc), static (_, _) => unitIO);

    public static PlugInDefinition Definition { get; } = new() {
        Registered = [Registration.CustomObject<ArchBrepObject>(), Registration.CustomObject<ArchCurveObject>()],
        Logger = PlugInTelemetry.Logger(),
        Commands = (s_actions + Seq(ArchPlacement.Definition, ArchSnap.Definition)).Map(static command => command with { Refusal = static (_, error) => ArchReason.Said(error) }).Strict(),
        Views = [ArchPanel.Definition.Panel],
        Stored = [s_holdsArches],
        Load = [
            ArchSnap.Load,
            DocumentEvents.Each(static doc => ArchObjects.Definition.Observe(doc) >> unless(doc.IsHeadless, WallOpening.Cuts.Follow(doc)).As(), headless: HeadlessSources.All, coalesce: false),
            DocumentEvents.Each(RetainLooks),
            IO.lift(static () => ArchWidget.Definition).Bind(static widget => widget.Show(new WidgetSource<ArchState>.Following(
                ArchState.OwnersOf,
                static (doc, id) => new WidgetSource<ArchState>.State(ArchState.Selected(doc, Some(id)), new WidgetHost.Overlay { Document = Some(doc), Owner = Some(id) }) {
                    Presence = IO.pure(WidgetPresence.Shown with { Waits = true }),
                    InspectionKey = Some(Eto.Forms.Keys.Control),
                    Drafted = held => Drafts(doc).SwapMaybeIO(active => held.IsSome == active.Contains(id) ? None : Some(held.IsSome ? active.Add(id) : active.Remove(id))).Map(unit),
                }))).Map(unit),
        ],
        Toolbars = new RuiFile {
            Toolbars = [new ToolbarDefinition(new(nameof(Arches)), [
                .. s_families.Map(static group => group.Map(static family => Item(family)).Strict()),
                [ArchSnap.Item, s_edit, .. s_actions.Map(static action => action.Item())],
            ])],
        },
    };

    // --- [WIDGET]

    private static Atom<HashSet<Guid>> Drafts(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(ArchesPlugIn), static _ => Atom(HashSet<Guid>()));

    private static IO<Unit> RetainLooks(RhinoDoc doc) {
        Atom<HashSet<Guid>> drafted = Drafts(doc);
        Atom<HashSet<Guid>> pinned = ArchState.Pinned(doc);
        return from looks in atomIO(Seq<ObjectLook>())
               let read = (from active in drafted.ValueIO
                           from held in pinned.ValueIO
                           from selected in active.IsEmpty && held.IsEmpty ? IO.pure(Seq<Guid>()) : ArchState.SelectedOwners(doc)
                           let drafting = selected.Exists(active.Contains)
                           let hidden = selected.Choose(id => Optional(doc.Objects.FindId(id))
                               .Filter(owner => drafting || (held.Contains(id) && ArchObjects.Definition.State(owner).ToOption().Bind(static arch => arch.StoneBay).IsSome)))
                               .Bind(ArchObjects.Definition.ObjectIds).Distinct().Strict()
                           let next = hidden.IsEmpty ? Seq<ObjectLook>() : Seq(new ObjectLook(new ObjectScope { Objects = hidden }) { Hidden = true })
                           from changed in looks.SwapMaybeIO(prior => prior == next ? None : Some(next))
                           select unit).OnMainThread
               from watched in (HostEvent.Of(drafted).Signal() + HostEvent.Of(pinned).Signal()
                   + DocumentEvents.ObjectReplaced.In(doc).Signal() + DocumentEvents.SelectionChanged.In(doc).Signal()
                   + DocumentEvents.GroupsChanged.In(doc).Signal() + DocumentEvents.AttributesChanged.In(doc).Signal())
                   .Signal(perTurn: true).Within(_ => read)
               from readied in read
               from enabled in new ViewConduit(doc) { Presence = ConduitPresence.LiveOnly, Looks = looks }.Enable()
               select unit;
    }

    // --- [TOOLBAR]

    internal static IconResource Icon(string name) => new IconResource.Embedded(typeof(ArchesPlugIn).Assembly, $"{name}.svg");

    private static CommandItem<Macro> Item(ArchFamily family)
        => Item(family.Types[0], new(family.Key + nameof(Arch)) { Caption = family.Title, Notes = family.Types.Map(static type => type.Title).Strict(), Icon = Icon(family.Types[0].Key) }) with {
            Groups = [family.Types.Map(static type => Item(type, new(type.Key) { Caption = type.Title, Help = type.Help, Icon = Icon(type.Key) }))],
        };

    private static CommandItem<Macro> Item(ArchType type, CommandPresentation shown)
        => ArchPlacement.Definition.Item(MacroStep.Of(ArchPlacement.Type, type)) with {
            Presentation = shown,
            Alternate = ArchPlacement.Definition.Item(MacroStep.Of(ArchPlacement.Type, type), MacroStep.Of(ArchPlacement.BothSides, value: true)) with {
                Presentation = shown with { Help = shown.Caption, Notes = [ArchPlacement.BothSides.Help.IfNone(ArchPlacement.BothSides.Name)] },
            },
        };
}
