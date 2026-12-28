using System.Globalization;
using Darkroom.Filmstrips;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Storage.Digests;
using SkiaSharp;

namespace Darkroom.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EffectPlate(View Caption, Option<View> Picture, Factor Aspect, bool Enabled, bool Near, bool Selected = false) : View.Component {
    private static readonly SKMatrix s_tilt = new(0.745f, -0.4f, 0f, 0.152f, 0.335f, 0f, 0.018f, -0.052f, 1f);
    private static readonly StyleRole s_edge = new(StyleRole.Card);
    private static readonly StyleSheet s_plate = new([(s_edge, ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Create(0.36f)))),
        Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1f })],
        States = [
            (StyleState.Hovered, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) }),
            (StyleState.Chosen, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Hue(HueRole.Mark))),
                Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2f })] }),
        ],
    })]);

    internal Option<(IO<Unit> Run, string Name)> Inspection { get; init; }

    public override View Build(BuildContext context)
        => Picture.Map(picture => {
            float gap = context.Theme.Points(Gap.Inset);
            float cap = context.Theme.Points(new StyleLength { Controls = 7f });
            float alongside = context.Width * 0.47f - gap;
            View caption = Caption.Stretched(PhysicalAxis.Horizontal);
            return alongside >= context.Theme.Points(new StyleLength { Controls = 2.75f })
                ? new Flex(PhysicalAxis.Horizontal, caption, Sized(picture, float.Min(alongside, cap))) { Gap = Gap.Inset, Align = UnitPoint.Center }
                : new Flex(PhysicalAxis.Vertical, caption, Sized(picture, float.Min(context.Width, cap))) { Gap = Gap.Inner };
        }).Map(static row => row.Stretched(PhysicalAxis.Horizontal)).IfNone(() => Caption.Stretched(PhysicalAxis.Horizontal));

    private View Sized(View picture, float width) {
        View card = new Layers(picture.Grown() with {
            Style = picture.Style with {
                Opacity = Enabled || Selected ? Fraction.MaxValue : Fraction.Half,
            }
        }) {
            Style = new(s_edge) { Rules = s_plate, States = Selected ? [StyleState.Chosen] : Near ? [StyleState.Hovered] : [] },
            Behavior = Behavior.None with {
                Interaction = Inspection.Map<Interaction>(held => new Interaction.Press(_ => held.Run)),
                Help = Inspection.Map<View>(static held => new Text(held.Name)),
            },
            Accessibility = Inspection.Map(held => new AccessibilityProperties { Role = AccessibilityRole.Button, Label = held.Name })
                .IfNone(AccessibilityProperties.Empty),
        };
        return ProjectedCard.Fit(Aspect, s_tilt, new SKSize(float.Max(0f, width - 2f), width))
            .Map<View>(sheet => sheet.Drawn(card, inset: new SKSize(1f, 3f))).IfNone(static () => new Layers());
    }
}

internal sealed record Film(Workspace Room, Effect Effect, bool Emphasized) : View.Component {
    public override View Build(BuildContext context) => new LivePicture(Pictured(Room, Effect, Emphasized, light: !context.Theme.Dark)) {
        Rules = ImageRules.Default with { Fit = ImageFit.Contain },
    }.Grown();

    internal static ItemPicture.Live Pictured(Workspace workspace, Effect effect, bool emphasized, bool light)
        => new((workspace.Picture.SourceId, workspace.Picture.Revision, workspace.Stack, effect.Id, emphasized, light),
            extent => RenderPicture.Film(PictureCache.Of(workspace.Document), workspace, effect with { On = true }, Wording.FilmGain(emphasized), light, extent)
                .Map(static produced => produced.Image));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectGallery {
    public static Seq<Group<Workspace>> Groups { get; } = [
        new() {
            Content = static (snapshot, query) => snapshot.Targets.Head.ToSeq().Bind(workspace =>
                workspace.RenderingPreview ? RenderRows.Rendering(workspace, snapshot.Format.Culture) : query.Value.Match(
                    Some: text => Gallery(workspace, query, text, snapshot.Format.Culture),
                    None: static () => [])),
        },
    ];

    internal static Seq<EffectKind> Available(EffectChain stack)
        => stack.Effects.Exists(static effect => effect is Effect<ImageFormation>)
            ? EffectCatalog.Standard.Kinds.Filter(static kind => kind is not EffectKind<ImageFormation>)
            : EffectCatalog.Standard.Kinds;

    private static (Seq<Looks.Look.Stack> Looks, Seq<Looks.Look.Single> Presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> Families)
        Searched(Workspace workspace, string text, CultureInfo culture) {
        Search search = Search.Of(text);
        Seq<EffectKind> available = Available(workspace.Stack).Strict();
        Seq<EffectKind> kinds = available.Filter(kind => search.Matches(kind.SearchTerms, culture)).Strict();
        ILookup<EffectFamily, EffectKind> classified = kinds.ToLookup(static kind => kind.Family);
        Seq<(EffectFamily Family, Seq<EffectKind> Members)> families = toSeq(EffectFamily.Items).Filter(classified.Contains)
            .Map(family => (Family: family, Members: toSeq(classified[family]).Strict())).Strict();
        Seq<Looks.Look.Stack> looks = workspace.Looks.Stacks.Filter(look => search.Matches(look.DisplayName(culture).Cons(look.Description(culture).ToSeq()), culture)).Strict();
        HashSet<EffectKind> offered = toHashSet(available);
        Seq<Looks.Look.Single> presets = toSeq(workspace.Looks.Looks.OfType<Looks.Look.Single>())
            .Filter(look => offered.Contains(look.Effect.Kind) && (search.Terms.IsEmpty ? look.Place.Writable : search.Matches(look.Name.Cons(look.Effect.Kind.SearchTerms), culture)))
            .Strict();
        return (looks, presets, families);
    }

    internal static IO<Unit> Submit(Workspace workspace, Bound<string> query, string text, CultureInfo culture)
        => Some(text).Filter(static phrase => !string.IsNullOrWhiteSpace(phrase)).Bind(phrase => {
            (Seq<Looks.Look.Stack> looks, Seq<Looks.Look.Single> presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> families) = Searched(workspace, phrase, culture);
            return looks.Head.Map(look => ApplyLook(workspace, look, culture))
                || families.Head.Bind(static family => family.Members.Head).Map(kind => Add(workspace, kind.First))
                || presets.Head.Map(look => ApplyPreset(workspace, look));
        }).Map(run => run >> CloseSearch(workspace, query)).IfNone(unitIO);

    private static IO<Unit> ApplyPreset(Workspace workspace, Looks.Look.Single look)
        => LookLibrary.Ready(workspace.Document, look) >> Add(workspace, look.Effect);

    internal static IO<Unit> ApplyLook(Workspace workspace, Looks.Look.Stack look, CultureInfo culture)
        => LookLibrary.Apply(workspace.Document, look, Wording.AppliedLook(look.DisplayName(culture), culture))
            >> Workspace.Write(workspace.Document, static view => view with { ModelReference = None });

    internal static IO<Unit> Updated(Workspace workspace, LookEdit edit, CultureInfo culture)
        => LookLibrary.Edit(workspace.Document, edit, Wording.Undo(edit, workspace.Looks, culture));

    private static IO<Unit> Add(Workspace workspace, Effect effect)
        => Commits.Commit(workspace.Document, Wording.Write(LocalText.Culture, "Undo.Effect.Added", ("name", effect.Kind.Name)),
               from stack in EffectList.State<GradeEffect, EffectChain>(workspace.Document)
               from trial in IO.lift(stack.TryInsert(effect))
               from saved in EffectList.Write<GradeEffect, EffectChain>(workspace.Document, trial.Stack)
               select trial.Edit.Effect.Id, echo: true).Bind(added => Workspace.Write(workspace.Document, view => view with { Open = view.Open.Add(added) }));

    private static IO<Unit> CloseSearch(Workspace workspace, Bound<string> query)
        => query.Write(EditPhase.Cancel, "") >> Workspace.Write(workspace.Document, static view => view with { Preview = None });

    private static Seq<Row<Workspace>> Gallery(Workspace workspace, Bound<string> query, string text, CultureInfo culture) {
        (Seq<Looks.Look.Stack> looks, Seq<Looks.Look.Single> presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> families) = Searched(workspace, text, culture);
        HashMap<EffectKind, int> present = toHashMap(workspace.Stack.Effects.CountBy(static effect => effect.Kind).Select(static row => (row.Key, row.Value)));
        string renderLooks = Wording.Write(culture, "Strip.RenderLooks");
        return families.IsEmpty && looks.IsEmpty && presets.IsEmpty
            ? [Row.Show<Workspace>(nameof(Search), _ => new View.Text(Wording.Write(culture, "Refusal.Search.Empty", ("query", text)))) with {
                Terms = [text],
            }]
            : [
                .. Cards(new Key.Named(nameof(Looks.Look.Stack)), renderLooks, looks, static look => PanelInterface.KeyOf(look.Id),
                    static (state, look) => state.Picture.Frame.Bind(frame => LookLibrary.ForFrame(look, state.Stack, frame).ToOption())
                        .Map<PicturePreview>(static stack => new PicturePreview.Chain(stack)),
                    (state, look) => ApplyLook(state, look, culture),
                    (state, look) => new Item<Looks.Look.Stack>(look.DisplayName(culture)) {
                        Note = EffectRows.MissingNote(EffectRows.MissingGuides(state, look.Needs.Guides), culture) || look.Description(culture),
                    }.Styled(picture: state.Picture.Frame.Map<ItemPicture>(frame => {
                        Fin<EffectChain> grade = LookLibrary.ForFrame(look, state.Stack, frame);
                        return new ItemPicture.Live((frame, state.Picture.Revision, grade), size =>
                            from bounds in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                            let extent = frame.Extent.Fitted(bounds)
                            from image in RenderPicture.Frame(PictureCache.Of(state.Document), state, grade, None,
                                new SKSizeI(extent.Width, extent.Height))
                            select image);
                    }))),
                .. families.Bind(group => Cards<EffectKind>(new Key.Named(group.Family.Caption), group.Family.Caption, group.Members,
                    static kind => new Key.Named(kind.Key), static (state, kind) => TrialPreview(state, kind.First),
                    (state, kind) => Add(state, kind.First),
                    (state, kind) => Face(state, kind, kind.Name, kind.First, present.Find(kind)
                        .Map(count => Wording.Write(culture, "Picture.ExistingEffects", ("count", count)))),
                    [Row.Run<Workspace>(Wording.Write(culture, "Picture.FamilyLay", ("family", group.Family.Caption)), state =>
                        TestStrip.Open(state, new StripSource.Family(group.Family)) >> CloseSearch(state, query)).Styled(icon: Overlays.IconFor("Strip"))])),
                .. Cards(new Key.Named(nameof(Looks.Look.Single)), Wording.Write(culture, "Picture.EffectPresets"), presets, static look => PanelInterface.KeyOf(look.Id),
                    static (state, look) => TrialPreview(state, look.Effect),
                    ApplyPreset,
                    (state, look) => Face(state, look, look.Name, look.Effect, Some(look.Effect.Kind.Name).Filter(name => !string.Equals(name, look.Name, StringComparison.Ordinal)))),
            ];

        Seq<Row<Workspace>> Cards<T>(Key key, string name, Seq<T> rows, Func<T, Key> identity, Func<Workspace, T, Option<PicturePreview>> preview,
            Func<Workspace, T, IO<Unit>> apply, Func<Workspace, T, Item<T>> face, Seq<Command<Workspace>> actions = default) where T : notnull
            => rows.IsEmpty ? [] : [new Group<Workspace>(new Items<Workspace, T>(new(key, name, _ => Some(rows))) {
                Ordered = false, Removable = false,
                Identity = Some(identity),
                Hovered = Some<Func<Workspace, Option<T>, IO<Unit>>>((state, item) =>
                    Workspace.Write(state.Document, view => view with { Preview = item.Bind(held => preview(state, held)) })),
                Activated = Some<Func<Workspace, T, IO<Unit>>>((state, item) => apply(state, item) >> CloseSearch(state, query)),
                Face = face,
            }.Styled(arrangement: PanelInterface.Gallery)) { Name = name, Actions = actions }.Styled(arrangement: PanelInterface.Gallery)];

        Item<T> Face<T>(Workspace state, T item, string name, Effect effect, Option<string> summary) where T : notnull {
            Option<string> missing = EffectRows.MissingNote(EffectRows.MissingGuides(state, effect), culture);
            return new Item<T>(name) {
                Terms = effect.Kind.SearchTerms,
                Note = missing || summary,
            }.Styled(picture: state.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(frame =>
                new ItemPicture.Live((frame, state.Picture.Revision, state.Stack, item, state.View.Spot), size =>
                    IO.lift(state.Stack.TryInsert(effect)).Bind(trial => RenderPicture.Proof(PictureCache.Of(state.Document), state, trial.Stack, trial.Edit.Effect, size,
                        PixelExtent.Validated(size.Width, size.Height).ToOption())))));
        }

        static Option<PicturePreview> TrialPreview(Workspace state, Effect effect)
            => Some(effect).Filter(held => state.Picture.Frame.IsSome && EffectRows.MissingGuides(state, held).IsEmpty)
                .Bind(held => state.Stack.TryInsert(held).ToOption()).Map<PicturePreview>(static trial => new PicturePreview.Chain(trial.Stack));
    }
}
