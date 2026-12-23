using System.Reflection;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI.Animation;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Icon.Vector;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record IconTreatment : Monoid<IconTreatment> {
    public sealed record Identity : IconTreatment;

    public sealed record Disabled : IconTreatment;

    public sealed record Greyscale : IconTreatment;

    public sealed record Faded(float Factor, Option<Color> Toward = default) : IconTreatment;

    public sealed record Palette(IconPalette Value) : IconTreatment;

    public sealed record Filtered(Func<Color, Color> Transform) : IconTreatment;

    public sealed record Modifiers(Seq<Modifier> Stack) : IconTreatment;

    public sealed record Sequence(Seq<IconTreatment> Steps) : IconTreatment;

    public static IconTreatment Empty { get; } = new Identity();

    public static IconTreatment For(ShadeKind kind)
        => kind switch {
            ShadeKind.Disabled or ShadeKind.DisabledSelected => new Disabled(),
            ShadeKind.Normal or ShadeKind.Hidden or ShadeKind.NormalSelected or ShadeKind.HiddenSelected or ShadeKind.Tentative => Empty,
        };

    public static IconTreatment For(IDocumentObject owner)
        => owner.FoundingObject.Activity is ObjectActivity.Disabled ? new Disabled() : Empty;

    public IconTreatment Combine(IconTreatment other)
        => (this, other) switch {
            (Identity, _) => other,
            (_, Identity) => this,
            (Sequence left, Sequence right) => new Sequence(left.Steps + right.Steps),
            (Sequence left, _) => new Sequence(left.Steps.Add(other)),
            (_, Sequence right) => new Sequence(this.Cons(right.Steps)),
            _ => new Sequence([this, other]),
        };

    public static IconTreatment operator +(IconTreatment left, IconTreatment right) => left.Combine(right);

    public IconContext Apply(IconContext context)
        => this switch {
            Identity => context,
            Disabled => Composed(context, context.WithDisabledFilter().Filter),
            Greyscale => Composed(context, context.WithGreyscaleFilter().Filter),
            Faded { Factor: var factor, Toward: var toward } =>
                Composed(context, context.WithFadingFilter(toward.IfNone(context.Background), float.Clamp(factor, 0f, 1f)).Filter),
            Palette { Value: var palette } => context.WithPalette(palette),
            Filtered { Transform: var transform } => Composed(context, transform),
            Modifiers { Stack.IsEmpty: true } => context,
            Modifiers { Stack: var stack } => Composed(context, new IconsSkin(context.Palette ?? IconPalette.Fallback, [.. stack]).ColourFilter),
            Sequence { Steps: var steps } => steps.Fold(context, static (current, step) => step.Apply(current)),
        };

    private static IconContext Composed(IconContext context, Func<Color, Color>? next)
        => (context.Filter, next) switch {
            (_, null) => context,
            (null, var step) => context.WithFilter(step),
            (var prior, var step) => context.WithFilter(color => step(prior(color))),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComponentIcons {
    public static Fin<IIcon> Embedded(Assembly assembly, string resource)
        => Try.lift(() => {
            using Stream? source = assembly.GetManifestResourceStream(resource);
            using StreamReader? reader = source is not null && resource.EndsWith(".svg", StringComparison.OrdinalIgnoreCase)
                ? new StreamReader(source, leaveOpen: true)
                : null;
            return (source, reader) switch {
                (null, _) => Fault.Of(RhinoReason.Missing, resource),
                (_, { } svg) => Svg(svg.ReadToEnd()).Map(static IIcon (icon) => icon).MapFail(error => Fault.Of(RhinoReason.Invalid, resource, inner: error)),
                (var stream, null) => Optional(AbstractIcon.FromStream(stream)).ToFin(Fault.Of(RhinoReason.Invalid, resource)),
            };
        }).Run()
            .MapFail(error => Fault.Of(RhinoReason.Invalid, resource, inner: error));

    public static Fin<VectorIcon> Svg(string xml)
        => Fault.Unless(!string.IsNullOrWhiteSpace(xml), RhinoReason.Invalid, nameof(xml))
            .Bind(_ => Try.lift(() => SvgIcon.FromXml(xml)).Run().MapFail(static error => Fault.Of(RhinoReason.Invalid, nameof(Svg), inner: error)));

    public static VectorIcon Vector(Size size, Action<Builder> draw) {
        Builder builder = new(size.Width, size.Height);
        draw(builder);
        return new(builder);
    }

    public static IconContext Drawing(Context context, RectangleF frame, Skin skin, Color substrate, IconTreatment? treatment = null) {
        IconContext drawing = new(context, frame, substrate, skin.Icons.Palette, skin.Icons.ColourFilter);
        return treatment is { } apply ? apply.Apply(drawing) : drawing;
    }

    public static IO<Unit> Transition(DocumentObject owner, string state, double value, Grasshopper2.UI.Animation.Duration? duration = null, Motion? motion = null)
        => (from icon in IO.lift(() => Conversions.Required(owner.Icon, subject: (owner.InstanceId, state)))
            from moved in Transition(icon, state, value, duration, motion)
            from refreshed in IO.lift(owner.OnDisplayChanged)
            select unit).OnMainThread;

    public static IO<Unit> Transition(IIcon icon, string state, double value, Grasshopper2.UI.Animation.Duration? duration = null, Motion? motion = null)
        => (from valid in IO.lift(() => Fault.Unless(double.IsFinite(value), RhinoReason.Invalid, (state, value)))
            from channel in IO.lift(() => Conversions.Required(icon.FindState(state), subject: state))
            from changed in iff(
                IO.lift(static () => Settings.Animations.Value),
                IO.lift(() => channel.Move(value, duration ?? Grasshopper2.UI.Animation.Duration.Normal, motion ?? channel.ValueUx.Motion)),
                IO.lift(() => channel.Set(value))).As()
            select unit).OnMainThread;

    public static IO<Bitmap> Raster(IIcon icon, Skin skin, Size size, Color substrate, int padding = 0, Func<IconContext, IconContext>? treatment = null)
        => Render(icon, skin, size, substrate, padding, treatment is { } apply ? apply : static drawing => drawing);

    public static IO<Bitmap> Raster(IIcon icon, Skin skin, Size size, Color substrate, IconTreatment treatment, int padding = 0)
        => Render(icon, skin, size, substrate, padding, treatment.Apply);

    public static IO<Bitmap> Shadow(AbstractIcon icon, Size size, int blur, float strength)
        => (IO.lift(() => (
                Fault.Unless(size.Width > 0 && size.Height > 0, RhinoReason.OutOfRange, size),
                Fault.Unless(blur >= 0, RhinoReason.OutOfRange, blur),
                Fault.Unless(float.IsFinite(strength) && strength is >= 0f and <= 1f, RhinoReason.OutOfRange, strength))
            .Apply(static (_, _, _) => unit).As())
            >> IO.lift(() => icon.DrawDropShadow(size, blur, strength))).OnMainThread;

    internal static Option<IIcon> Conventional(Assembly assembly, string name)
        => TryRead(assembly, $"grasshopper/{name}.ghicon")
            || Optional(Folders.TryFindResourceUri(assembly, name + ".ghicon")).Bind(resource => TryRead(assembly, resource))
            || TryRead(assembly, $"grasshopper/{name}.svg")
            || Optional(Folders.TryFindResourceUri(assembly, name + ".svg")).Bind(resource => TryRead(assembly, resource));

    private static Option<IIcon> TryRead(Assembly assembly, string resource) => Embedded(assembly, resource).ToOption();

    private static IO<Bitmap> Render(IIcon icon, Skin skin, Size size, Color substrate, int padding, Func<IconContext, IconContext> treatment)
        => (IO.lift(() => (
                Fault.Unless(padding >= 0, RhinoReason.OutOfRange, padding),
                Fault.Unless(size.Width > 0 && size.Height > 0, RhinoReason.OutOfRange, size))
            .Apply(static (_, _) => unit).As())
            >> Scopes.Transfer(
                () => new Bitmap(checked(size.Width + padding * 2), checked(size.Height + padding * 2), PixelFormat.Format32bppRgba),
                target => IO.lift(() => {
                    using Graphics graphics = new(target);
                    graphics.Clear(Colors.Transparent);
                    graphics.AntiAlias = true;
                    graphics.ImageInterpolation = ImageInterpolation.High;
                    icon.Draw(treatment(Drawing(Context.CreateFromBitmap(target, graphics), new RectangleF(padding, padding, size.Width, size.Height), skin, substrate)));
                    return target;
                }))).OnMainThread;
}
