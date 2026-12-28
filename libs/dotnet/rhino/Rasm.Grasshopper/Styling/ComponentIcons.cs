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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComponentIcons {
    // --- [READING]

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

    // --- [DRAWING]

    extension(Skin skin) {
        public IconContext Drawing(Context context, RectangleF frame, Color substrate) => new(context, frame, substrate, skin.Icons.Palette, skin.Icons.ColourFilter);
    }

    extension(IconContext drawing) {
        public IconContext Treated(Func<IconContext, IconContext> treatment)
            => (drawing.Filter, treatment(drawing.WithFilter(null))) switch {
                ( { } prior, { Filter: { } next } treated) => treated.WithFilter(color => next(prior(color))),
                (var prior, { Filter: null } treated) => treated.WithFilter(prior),
                (_, var treated) => treated,
            };
    }

    extension(IIcon icon) {
        public IO<Unit> Transition(string state, double value, Grasshopper2.UI.Animation.Duration? duration = null, Motion? motion = null)
            => (from valid in IO.lift(() => Fault.Unless(double.IsFinite(value), RhinoReason.Invalid, (state, value)))
                from channel in IO.lift(() => Conversions.Required(icon.FindState(state), subject: state))
                from changed in iff(
                    IO.lift(static () => Settings.Animations.Value),
                    IO.lift(() => channel.Move(value, duration ?? Grasshopper2.UI.Animation.Duration.Normal, motion ?? channel.ValueUx.Motion)),
                    IO.lift(() => channel.Set(value))).As()
                select unit).OnMainThread;

        public IO<Bitmap> Raster(Skin skin, Size size, Color substrate, int padding = 0, Func<IconContext, IconContext>? treatment = null)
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
                        icon.Draw(skin.Drawing(Context.CreateFromBitmap(target, graphics), new RectangleF(padding, padding, size.Width, size.Height), substrate)
                            .Treated(treatment ?? identity));
                        return target;
                    }))).OnMainThread;
    }

    extension(DocumentObject owner) {
        public IO<Unit> Transition(string state, double value, Grasshopper2.UI.Animation.Duration? duration = null, Motion? motion = null)
            => (from icon in IO.lift(() => Conversions.Required(owner.Icon, subject: (owner.InstanceId, state)))
                from moved in icon.Transition(state, value, duration, motion)
                from refreshed in IO.lift(owner.OnDisplayChanged)
                select unit).OnMainThread;
    }

    // --- [CONVENTIONS]

    internal static Option<IIcon> Conventional(Assembly assembly, string name)
        => TryRead(assembly, $"grasshopper/{name}.ghicon")
            || Optional(Folders.TryFindResourceUri(assembly, name + ".ghicon")).Bind(resource => TryRead(assembly, resource))
            || TryRead(assembly, $"grasshopper/{name}.svg")
            || Optional(Folders.TryFindResourceUri(assembly, name + ".svg")).Bind(resource => TryRead(assembly, resource));

    private static Option<IIcon> TryRead(Assembly assembly, string resource) => Embedded(assembly, resource).ToOption();
}
