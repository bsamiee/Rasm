using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Extensions;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Styling;

public static class CanvasAppearance {
    private static readonly ConditionalWeakTable<Canvas, Observation> s_observed = new();
    private static readonly ConditionalWeakTable<CanvasSkin, ToneField.Uniform> s_paper = new();
    private static readonly Lazy<Seq<SKTypeface>> s_fonts = new(static () => {
        _ = Grasshopper2.Eto.Drawing.StandardFonts.Mono();
        string directory = Folders.ResourceFolder(ResourceFolder.Fonts);
        return Directory.Exists(directory)
            ? toSeq(Directory.EnumerateFiles(directory, "*.ttf", SearchOption.AllDirectories))
                .Choose(static path => Optional(SKTypeface.FromFile(path))).Strict()
            : [];
    });

    public static Shaping Typography() => new(s_fonts.Value);

    public static HostAppearance Of(HostAppearance platform, Skin skin) => Of(platform, skin, skin.Shades[ShadeKind.Normal]);

    public static HostAppearance Of(HostAppearance platform, Skin skin, Shade shade) {
        Font word = skin.Shape.FontWord;
        Color surface = skin.Canvas.Foreground.Composite(shade.Apex);
        return platform with {
            Palette = platform.Palette with {
                Ground = EtoAppearance.Tone(surface),
                Ink = EtoAppearance.Tone(surface.Composite(shade.Text)),
                Accent = EtoAppearance.Tone(skin.Shades[ShadeKind.NormalSelected].Apex),
            },
            Face = EtoAppearance.Face(word),
            TextSize = word.Size * Grasshopper2.Eto.Drawing.StandardFonts.PixelsPerPoint,
            CodeFace = TextFace.Tabular.Combine(platform.CodeFace).Combine(EtoAppearance.Face(skin.Shape.FontCode)),
            ControlHeight = StandardLayout.ParameterMinHeight,
            CornerShare = float.Clamp(skin.Shape.Corners.Largest / StandardLayout.ParameterMinHeight, 0f, 0.5f),
            Choices = Settings.Animations.Value ? platform.Choices : platform.Choices.TryAdd(DisplayChoice.LessMotion),
        };
    }

    public static HostEvent<Unit> Watch(Canvas canvas) => s_observed.GetValue(canvas, static current => new Observation(current)).Changed;

    public static Option<ToneField> Beneath(Skin skin) => Some<ToneField>(s_paper.GetValue(skin.Canvas, CanvasTones));

    private static ToneField.Uniform CanvasTones(CanvasSkin paper) {
        GridSkin grid = paper.GridSkin;
        (float darkest, float lightest) = new[] { paper.Background, paper.Foreground }
            .SelectMany(layer => new[] {
                layer,
                layer.Composite(grid.ThinColour),
                layer.Composite(grid.ThickColour),
                layer.Composite(grid.ThinColour).Composite(grid.ThickColour),
                layer.Composite(grid.ThickColour).Composite(grid.ThinColour),
            })
            .Select(static color => (float)EtoAppearance.Tone(color).RelativeLuminance)
            .Aggregate((Darkest: 1f, Lightest: 0f), static (range, luma) => (float.Min(range.Darkest, luma), float.Max(range.Lightest, luma)));
        return new(darkest, lightest);
    }

    private sealed class Observation(Canvas canvas) {
        private EnvIO? _scope;
        private Action<Unit>? _changed;

        public HostEvent<Unit> Changed => new(nameof(Canvas.Skin), listener => Scopes.Acquired(IO.lift(() => Attach(listener)).OnMainThread,
            attached => IO.lift(() => Detach(attached)).OnMainThread).Map(unit));

        private Fin<Action<Unit>> Attach(Action<Unit> listener)
            => (_scope is { } active ? FinSucc(active) : Started()).Map(scope => {
                _scope = scope;
                _changed += listener;
                return listener;
            });

        private void Detach(Action<Unit> listener) {
            _changed -= listener;
            if (_changed is null) {
                _scope?.Dispose();
                _scope = null;
            }
        }

        private Fin<EnvIO> Started() {
            EnvIO scope = EnvIO.New(token: CancellationToken.None);
            HostEvent<Unit> painted = HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintBackground += handler,
                handler => canvas.AfterPaintBackground -= handler)
                .Distinct(static _ => unit, paint => {
                    Skin skin = paint.Skin;
                    return (canvas.SkinLit, canvas.SkinDim, skin.Shades, skin.Shape, skin.Canvas, skin.Messaging, skin.Icons);
                }).Signal();
            return (GrasshopperTheme.AppearanceChanged + painted).PerTurn().Signal().Subscribe(change => _changed?.Invoke(change))
                .RunSafe(scope).Match(Succ: _ => FinSucc(scope), Fail: error => {
                    scope.Dispose();
                    return FinFail<EnvIO>(error);
                });
        }
    }
}
