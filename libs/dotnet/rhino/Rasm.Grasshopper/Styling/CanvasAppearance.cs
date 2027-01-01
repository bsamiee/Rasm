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
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShadeState(bool Selected = false, bool Hidden = false, bool Disabled = false, bool Focused = false, bool Hovered = false, bool Tentative = false) {
    public static ShadeState Normal { get; } = new();

    private (ShadeKind Normal, ShadeKind Selected) Kinds => (Tentative, Disabled, Hidden) switch {
        (true, _, _) => (ShadeKind.Tentative, ShadeKind.Tentative),
        (false, true, _) => (ShadeKind.Disabled, ShadeKind.DisabledSelected),
        (false, false, true) => (ShadeKind.Hidden, ShadeKind.HiddenSelected),
        (false, false, false) => (ShadeKind.Normal, ShadeKind.NormalSelected),
    };

    internal ShadeKind SelectedKind => Kinds.Selected;
    public ShadeKind Kind => Selected ? SelectedKind : Kinds.Normal;

    public static ShadeState Of(IDocumentObject owner, Canvas? canvas = null, bool hovered = false) {
        IDocumentObject founding = owner.FoundingObject;
        bool focused = owner.Attributes is IResponsive { Responder.HasFocus: true }
            || founding.Attributes is IResponsive { Responder.HasFocus: true }
            || (canvas is { FocusObject: { } focus } && (ReferenceEquals(focus, owner.Attributes) || ReferenceEquals(focus, founding.Attributes)));
        return new(
            Selected: founding.Selected,
            Hidden: founding.Display is not ObjectDisplay.Visible,
            Disabled: founding.Activity is ObjectActivity.Disabled,
            Focused: focused,
            Hovered: hovered);
    }

    public IconContext Drawn(IconContext icon)
        => Kind is ShadeKind.Disabled or ShadeKind.DisabledSelected ? icon.Treated(static drawing => drawing.WithDisabledFilter()) : icon;

    public Shade Resolve(Skin skin, float hoverBlend = 0.5f) {
        Shade selected = skin.Shades[SelectedKind];
        Shade normal = skin.Shades[Kinds.Normal];
        Shade hover = Hovered && !Selected && !Tentative ? normal.Interpolate(selected, float.Clamp(hoverBlend, 0f, 1f)) : normal;
        return Selected || Tentative ? selected : Focused ? hover.WithEdge(selected.Edge) : hover;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasAppearance {
    private sealed record Watched(HostEvent<Unit> Changed, HostEvent<Unit> Left, Atom<uint> Nudges);

    private static readonly ConditionalWeakTable<Canvas, Watched> s_watched = [];
    private static readonly ConditionalWeakTable<CanvasSkin, ToneField.Uniform> s_paper = [];
    private static readonly IO<FontCatalog> s_catalog = Scopes.Acquired(IO.lift(Typography)).OnMainThread;
    private static readonly IO<FontCatalog> s_shared = Scopes.PerSession(s_catalog);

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

    public static FontCatalog Typography() => new(s_fonts.Value);

    internal static IO<FontCatalog> Fonts => Session.Owner.Bind(static owner => owner.IsSome ? s_shared : s_catalog);

    public static HostAppearance Of(HostAppearance platform, Skin skin, Shade shade)
        => Build(platform, skin, shade, skin.Shades[ShadeKind.NormalSelected].Apex);

    public static HostAppearance Of(HostAppearance platform, Skin skin, ShadeState? state = null) {
        ShadeState shown = state ?? ShadeState.Normal;
        return Build(platform, skin, shown.Resolve(skin), skin.Shades[shown.SelectedKind].Apex);
    }

    public static HostEvent<Unit> Watch(Canvas canvas) => Events(canvas).Changed;

    private static Watched Events(Canvas canvas)
        => s_watched.GetValue(canvas, static shown => {
            Atom<uint> nudges = Atom(0u);
            HostEvent<Unit> platform = new(nameof(EtoAppearance), deliver => Scopes.Acquired(EtoAppearance.Watch(shown, IO.lift(() => deliver(unit))).OnMainThread,
                static held => IO.lift(held.Dispose).OnMainThread).Map(unit));
            HostEvent<Unit> left = HostEvent.Of<MouseEventArgs>(handler => shown.MouseLeave += handler, handler => shown.MouseLeave -= handler).Signal().Shared();
            return new Watched((platform + GrasshopperTheme.AppearanceChanged + HostEvent.Of(nudges).Signal()
                + HostEvent.Of<CanvasPaintEventArgs>(handler => shown.AfterPaintBackground += handler, handler => shown.AfterPaintBackground -= handler)
                    .Distinct(static _ => unit, paint => Look(shown, paint.Skin)).Signal()).Signal(perTurn: true).Shared(), left, nudges);
        });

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
                HostEvent.Of(handler => responder.GotFocus += handler, handler => responder.GotFocus -= handler)
                + HostEvent.Of(handler => responder.LostFocus += handler, handler => responder.LostFocus -= handler)
                + HostEvent.Of<Action<ResponseMouseArgs>, Unit>(handler => responder.MouseOverHook += handler, handler => responder.MouseOverHook -= handler,
                    static react => _ => react(unit)).Choose(_ => SetHover(hovered, next: true))
                + HostEvent.Of<Action, Unit>(handler => responder.MouseLeaveHook += handler, handler => responder.MouseLeaveHook -= handler,
                    static react => () => react(unit)).Choose(_ => SetHover(hovered, next: false))));
            Watched events = Events(canvas);
            HostEvent<Unit> changes = objectEvents + interactionEvents + events.Left.Choose(_ => SetHover(hovered, next: false));
            Option<ShadeState> Appearance(Unit _) => Some(ShadeState.Of(owner, canvas, hovered.Value.Value));
            return (changes.Signal(perTurn: true).Choose(Appearance).Distinct(static _ => unit, static state => state) + events.Changed.Choose(Appearance)).Subscribe(deliver);
        }));
    }

    public static ToneField Beneath(Skin skin) => s_paper.GetValue(skin.Canvas, CanvasTones);

    internal static void Notify(Canvas canvas)
        => ignore(s_watched.TryGetValue(canvas, out Watched? watched) ? watched.Nudges.Swap(static count => unchecked(count + 1)) : 0u);

    private static object Look(Canvas canvas, Skin skin) => (canvas.SkinLit, canvas.SkinDim, skin.Shades, skin.Shape, skin.Canvas, skin.Messaging, skin.Icons);

    private static Option<Unit> SetHover(Atom<(bool Value, bool Changed)> cell, bool next)
        => Conversions.Present(cell.Swap(held => (next, held.Value != next)).Changed, unit);

    private static HostAppearance Build(HostAppearance platform, Skin skin, Shade shade, Color accent) {
        Font word = skin.Shape.FontWord;
        FillDescription fill = shade.Overlay;
        Option<Color> overlay = fill.IsAssigned
            ? Some(fill.Colour0.WithA(fill.Colour0.A * fill.Alpha).MoveTo(fill.Colour1.WithA(fill.Colour1.A * fill.Alpha), fill.Hatch))
            : None;
        Color baseSurface = skin.Canvas.Foreground.Composite(shade.Apex);
        Color surface = overlay.Fold(baseSurface, static (below, top) => below.Composite(top));
        Color ink = overlay.Fold(baseSurface.Composite(shade.Text), static (below, top) => below.Composite(top));
        return platform with {
            ColorScheme = platform.ColorScheme with {
                Ground = EtoAppearance.Tone(surface),
                Ink = EtoAppearance.Tone(ink),
                Accent = EtoAppearance.Tone(skin.Canvas.Foreground.Composite(accent)),
            },
            TextStyle = EtoAppearance.Style(word),
            TextSize = word.Size * StandardFonts.PixelsPerPoint,
            CodeStyle = TextStyle.Tabular.Combine(platform.CodeStyle).Combine(EtoAppearance.Style(skin.Shape.FontCode)),
            ControlHeight = StandardLayout.ParameterMinHeight,
            CornerShare = float.Clamp(skin.Shape.Corners.Largest / StandardLayout.ParameterMinHeight, 0f, 0.5f),
            Choices = Settings.Animations.Value ? platform.Choices : platform.Choices.TryAdd(DisplayChoice.LessMotion),
        };
    }

    private static ToneField.Uniform CanvasTones(CanvasSkin paper) {
        GridSkin grid = paper.GridSkin;
        bool thin = grid.HorizontalFrequency is not 0 || grid.VerticalFrequency is not 0;
        bool thick = grid.HorizontalFrequency >= 0 || grid.VerticalFrequency >= 0;
        return new(LuminanceRange.Covering(Seq(paper.Background, paper.Foreground)
            .Bind(layer => Seq(
                Some(layer),
                Conversions.Present(thin, layer.Composite(grid.ThinColour)),
                Conversions.Present(thick, layer.Composite(grid.ThickColour)),
                Conversions.Present(thin && thick, layer.Composite(grid.ThinColour).Composite(grid.ThickColour)),
                Conversions.Present(thin && thick, layer.Composite(grid.ThickColour).Composite(grid.ThinColour))).Choose(identity))
            .Map(static color => EtoAppearance.Tone(color).RelativeLuminance)).IfNone(LuminanceRange.Full));
    }
}
