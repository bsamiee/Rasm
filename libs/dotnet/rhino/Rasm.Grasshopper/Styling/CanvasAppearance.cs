using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Presentation.Eto.Styling;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Styling;

public sealed record ShadeState(bool Selected = false, bool Hidden = false, bool Disabled = false, bool Focused = false, bool Hovered = false, bool Tentative = false) {
    public static ShadeState Normal { get; } = new();

    public static ShadeState Of(IDocumentObject owner, Canvas? canvas = null, bool hovered = false) {
        IDocumentObject founding = owner.FoundingObject;
        bool focused = owner.Attributes is IResponsive { Responder.HasFocus: true }
            || founding.Attributes is IResponsive { Responder.HasFocus: true }
            || (canvas is { FocusObject: { } focus } && (ReferenceEquals(focus, owner.Attributes) || ReferenceEquals(focus, founding.Attributes)));
        return new(
            Selected: founding.Selected,
            Hidden: founding.Display != ObjectDisplay.Visible,
            Disabled: founding.Activity == ObjectActivity.Disabled,
            Focused: focused,
            Hovered: hovered);
    }

    public ShadeKind BaseKind
        => (Tentative, Disabled, Hidden) switch {
            (true, _, _) => ShadeKind.Tentative,
            (false, true, _) => ShadeKind.Disabled,
            (false, false, true) => ShadeKind.Hidden,
            (false, false, false) => ShadeKind.Normal,
        };

    public ShadeKind SelectedKind
        => (Tentative, Disabled, Hidden) switch {
            (true, _, _) => ShadeKind.Tentative,
            (false, true, _) => ShadeKind.DisabledSelected,
            (false, false, true) => ShadeKind.HiddenSelected,
            (false, false, false) => ShadeKind.NormalSelected,
        };

    public ShadeKind Kind => Selected ? SelectedKind : BaseKind;

    public IconTreatment Treatment => IconTreatment.For(Kind);

    public Shade Resolve(Skin skin, float hoverBlend = 0.5f)
        => (Selected || Tentative, Focused, Hovered) switch {
            (true, _, _) => skin.Shades[Kind],
            (false, true, true) => skin.Shades[BaseKind].Interpolate(skin.Shades[SelectedKind], float.Clamp(hoverBlend, 0f, 1f)).WithEdge(skin.Shades[SelectedKind].Edge),
            (false, true, false) => skin.Shades[BaseKind].WithEdge(skin.Shades[SelectedKind].Edge),
            (false, false, true) => skin.Shades[BaseKind].Interpolate(skin.Shades[SelectedKind], float.Clamp(hoverBlend, 0f, 1f)),
            (false, false, false) => skin.Shades[BaseKind],
        };
}

public static class CanvasAppearance {
    private static readonly ConditionalWeakTable<Canvas, Observation> s_observed = new();
    private static readonly ConditionalWeakTable<CanvasSkin, ToneField.Uniform> s_paper = new();
    private static readonly Lazy<Seq<SKTypeface>> s_fonts = new(static () => {
        _ = StandardFonts.Mono();
        using Font script = StandardFonts.Script();
        string directory = Folders.ResourceFolder(ResourceFolder.Fonts);
        return Directory.Exists(directory)
            ? toSeq(Directory.EnumerateFiles(directory, "*.*", SearchOption.AllDirectories))
                .Filter(static path => Path.GetExtension(path) is var ext
                    && (string.Equals(ext, ".ttf", StringComparison.OrdinalIgnoreCase) || string.Equals(ext, ".otf", StringComparison.OrdinalIgnoreCase)))
                .Choose(static path => Optional(SKTypeface.FromFile(path))).Strict()
            : [];
    });

    public static Shaping Typography() => new(s_fonts.Value);

    public static HostAppearance Of(HostAppearance platform, Skin skin) => Of(platform, skin, skin.Shades[ShadeKind.Normal]);

    public static HostAppearance Of(HostAppearance platform, Skin skin, Shade shade)
        => Build(platform, skin, shade, skin.Shades[ShadeKind.NormalSelected].Apex);

    public static HostAppearance Of(HostAppearance platform, Skin skin, ShadeState state)
        => Build(platform, skin, state.Resolve(skin), skin.Shades[state.SelectedKind].Apex);

    public static HostAppearance Of(HostAppearance platform, Skin skin, IDocumentObject owner, Canvas? canvas = null, bool hovered = false)
        => Of(platform, skin, ShadeState.Of(owner, canvas, hovered));

    public static HostEvent<Unit> Watch(Canvas canvas) => s_observed.GetValue(canvas, static current => new Observation(current)).Changed;

    public static HostEvent<ShadeState> Watch(Canvas canvas, IDocumentObject owner) {
        IDocumentObject founding = owner.FoundingObject;
        Seq<IDocumentObject> targets = ReferenceEquals(owner, founding) ? [owner] : [owner, founding];
        Seq<Responses> responders = toSeq(targets
            .Choose(static item => Optional(item.Attributes as IResponsive).Map(static responsive => responsive.Responder))
            .DistinctBy(static responder => responder, ReferenceEqualityComparer.Instance)).Strict();
        HostEvent<Unit> objectEvents = Monoid.combine(targets.Map(static item =>
            HostEvent.Of<ObjectEventArgs>(handler => item.SelectedChanged += handler, handler => item.SelectedChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => item.ActivityChanged += handler, handler => item.ActivityChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => item.DisplayChanged += handler, handler => item.DisplayChanged -= handler).Signal()));
        return new(nameof(ShadeState), deliver => atomIO((Value: false, Changed: false)).Bind(hovered => {
            HostEvent<Unit> interactionEvents = Monoid.combine(responders.Map(responder =>
                HostEvent.Of<EventHandler, EventArgs>(handler => responder.GotFocus += handler, handler => responder.GotFocus -= handler, static react => (_, args) => react(args)).Signal()
                + HostEvent.Of<EventHandler, EventArgs>(handler => responder.LostFocus += handler, handler => responder.LostFocus -= handler, static react => (_, args) => react(args)).Signal()
                + HostEvent.Of<Action<ResponseMouseArgs>, Unit>(handler => responder.MouseOverHook += handler, handler => responder.MouseOverHook -= handler,
                    static react => _ => react(unit)).Choose(_ => SetHover(hovered, next: true))
                + HostEvent.Of<Action, Unit>(handler => responder.MouseLeaveHook += handler, handler => responder.MouseLeaveHook -= handler,
                    static react => () => react(unit)).Choose(_ => SetHover(hovered, next: false))));
            HostEvent<Unit> canvasLeave = HostEvent.Of<MouseEventArgs>(handler => canvas.MouseLeave += handler, handler => canvas.MouseLeave -= handler)
                .Choose(_ => SetHover(hovered, next: false));
            return (Watch(canvas) + objectEvents + interactionEvents + canvasLeave)
                .PerTurn()
                .Choose(_ => Some(ShadeState.Of(owner, canvas, hovered.Value.Value)))
                .Distinct(static _ => unit, state => (state, canvas.SkinLit, canvas.SkinDim, canvas.Skin.Shades, canvas.Skin.Shape, canvas.Skin.Canvas, canvas.Skin.Messaging, canvas.Skin.Icons))
                .Subscribe(deliver);
        }));
    }

    public static Option<ToneField> Beneath(Skin skin) => Some<ToneField>(s_paper.GetValue(skin.Canvas, CanvasTones));

    internal static void Notify(Canvas canvas)
        => ignore(s_observed.TryGetValue(canvas, out Observation? observed) ? observed.Notify() : unit);

    private static Option<Unit> SetHover(Atom<(bool Value, bool Changed)> cell, bool next)
        => Conversions.Present(cell.Swap(held => (next, held.Value != next)).Changed, unit);

    private static HostAppearance Build(HostAppearance platform, Skin skin, Shade shade, Color accent) {
        Font word = skin.Shape.FontWord;
        Option<Color> overlay = shade.Overlay switch {
            { IsAssigned: false } => None,
            { Hatch: <= 0f } fill => Some(fill.Colour0.WithA(fill.Colour0.A * fill.Alpha)),
            { Hatch: >= 1f } fill => Some(fill.Colour1.WithA(fill.Colour1.A * fill.Alpha)),
            var fill => Some(fill.Colour0.WithA(fill.Colour0.A * fill.Alpha).MoveTo(fill.Colour1.WithA(fill.Colour1.A * fill.Alpha), fill.Hatch)),
        };
        Color baseSurface = skin.Canvas.Foreground.Composite(shade.Apex);
        Color surface = overlay.Fold(baseSurface, static (below, top) => below.Composite(top));
        Color ink = overlay.Fold(baseSurface.Composite(shade.Text), static (below, top) => below.Composite(top));
        return platform with {
            Palette = platform.Palette with {
                Ground = EtoAppearance.Tone(surface),
                Ink = EtoAppearance.Tone(ink),
                Accent = EtoAppearance.Tone(skin.Canvas.Foreground.Composite(accent)),
            },
            Face = EtoAppearance.Face(word),
            TextSize = word.Size * StandardFonts.PixelsPerPoint,
            CodeFace = TextFace.Tabular.Combine(platform.CodeFace).Combine(EtoAppearance.Face(skin.Shape.FontCode)),
            ControlHeight = StandardLayout.ParameterMinHeight,
            CornerShare = float.Clamp(skin.Shape.Corners.Largest / StandardLayout.ParameterMinHeight, 0f, 0.5f),
            Choices = Settings.Animations.Value ? platform.Choices : platform.Choices.TryAdd(DisplayChoice.LessMotion),
        };
    }

    private static ToneField.Uniform CanvasTones(CanvasSkin paper) {
        GridSkin grid = paper.GridSkin;
        bool thin = grid.HorizontalFrequency is not 0 || grid.VerticalFrequency is not 0;
        bool thick = grid.HorizontalFrequency >= 0 || grid.VerticalFrequency >= 0;
        (float darkest, float lightest) = Seq(paper.Background, paper.Foreground)
            .Bind(layer => Seq(
                Some(layer),
                Conversions.Present(thin, layer.Composite(grid.ThinColour)),
                Conversions.Present(thick, layer.Composite(grid.ThickColour)),
                Conversions.Present(thin && thick, layer.Composite(grid.ThinColour).Composite(grid.ThickColour)),
                Conversions.Present(thin && thick, layer.Composite(grid.ThickColour).Composite(grid.ThinColour))).Choose(identity))
            .Map(static color => (float)EtoAppearance.Tone(color).RelativeLuminance)
            .Fold((Darkest: 1f, Lightest: 0f), static (range, luma) => (float.Min(range.Darkest, luma), float.Max(range.Lightest, luma)));
        return new(darkest, lightest);
    }

    private sealed class Observation(Canvas canvas) {
        private readonly Ref<Option<(EnvIO Scope, HashMap<object, Action<Unit>> Listeners)>> _state = Ref(Option<(EnvIO, HashMap<object, Action<Unit>>)>.None);
        private readonly Atom<uint> _nudges = Atom(0u);

        public HostEvent<Unit> Changed
            => new(nameof(Canvas.Skin), listener => Scopes.Acquired(Attach(listener), Detach).Map(unit));

        internal Unit Notify() {
            _ = _nudges.Swap(static count => unchecked(count + 1));
            return unit;
        }

        private IO<object> Attach(Action<Unit> listener) {
            object token = new();
            return _state.Exchange(current => current.Map(held => (held.Scope, held.Listeners.Add(token, listener))))
                .Bind(prior => prior.Match(
                    Some: _ => IO.pure(token),
                    None: () => IO.lift(Started).Bind(scope => _state.Exchange(current => current.Match(
                            Some: held => Some((held.Scope, held.Listeners.Add(token, listener))),
                            None: () => Some((scope, HashMap((token, listener))))))
                        .Bind(raced => raced.IsSome ? IO.lift(scope.Dispose).Map(_ => token) : IO.pure(token)))))
                .OnMainThread;
        }

        private IO<Unit> Detach(object token)
            => _state.Exchange(current => current.Bind(held => {
                HashMap<object, Action<Unit>> next = held.Listeners.Remove(token);
                return next.IsEmpty ? None : Some((held.Scope, next));
            }))
                .Bind(prior => prior.Filter(held => held.Listeners.Count is 1 && held.Listeners.ContainsKey(token))
                    .Traverse(static held => IO.lift(held.Scope.Dispose)).As().Map(unit))
                .OnMainThread;

        private Fin<EnvIO> Started() {
            EnvIO scope = EnvIO.New(token: CancellationToken.None);
            HostEvent<Unit> painted = HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintBackground += handler,
                handler => canvas.AfterPaintBackground -= handler)
                .Distinct(static _ => unit, paint => {
                    Skin skin = paint.Skin;
                    return (canvas.SkinLit, canvas.SkinDim, skin.Shades, skin.Shape, skin.Canvas, skin.Messaging, skin.Icons);
                }).Signal();
            return (GrasshopperTheme.AppearanceChanged + painted + HostEvent.Of(_nudges).Signal())
                .PerTurn().Signal()
                .Subscribe(change => _state.Value.Iter(held => toSeq(held.Listeners.Values).Iter(listener => listener(change))))
                .RunSafe(scope)
                .Match(Succ: _ => FinSucc(scope), Fail: error => {
                    scope.Dispose();
                    return FinFail<EnvIO>(error);
                });
        }
    }
}
