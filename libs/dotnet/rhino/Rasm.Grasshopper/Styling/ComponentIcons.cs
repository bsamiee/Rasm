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

public static class ComponentIcons {
    public static Fin<IIcon> Embedded(Assembly assembly, string resource)
        => from opened in Try.lift(() => Read(assembly, resource)).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, resource, inner: error))
           from icon in Conversions.Required(opened, subject: resource)
           select icon;

    public static VectorIcon Vector(Size size, Action<Builder> draw) {
        Builder builder = new(size.Width, size.Height);
        draw(builder);
        return new(builder);
    }

    public static IO<Unit> Transition(DocumentObject owner, string state, double value, Duration? duration = null, Motion? motion = null)
        => (from valid in IO.lift(() => Fault.Unless(double.IsFinite(value), RhinoReason.Invalid, (state, value)))
            from channel in IO.lift(() => Conversions.Required(owner.Icon.FindState(state), subject: (owner.InstanceId, state)))
            from changed in IO.lift(() => {
                if (Settings.Animations.Value)
                    owner.Icon.MoveState(value, channel.Name, duration, motion);
                else
                    channel.Set(value);
                owner.OnDisplayChanged();
            })
            select unit).OnMainThread;

    public static IO<Bitmap> Raster(IIcon icon, Skin skin, Size size, Color substrate, int padding = 0, Func<IconContext, IconContext>? treatment = null)
        => IO.lift(() => Render(icon, skin.Icons, size, substrate, padding, treatment)).OnMainThread;

    internal static Option<IIcon> Conventional(Assembly assembly, string name)
        => Optional(Read(assembly, $"grasshopper/{name}.ghicon"))
            || Optional(Folders.TryFindResourceUri(assembly, name + ".ghicon")).Bind(resource => Optional(Read(assembly, resource)))
            || Optional(Read(assembly, $"grasshopper/{name}.svg"));

    private static IIcon? Read(Assembly assembly, string resource) {
        using Stream? source = assembly.GetManifestResourceStream(resource);
        if (source is null) return null;
        if (!resource.EndsWith(".svg", StringComparison.OrdinalIgnoreCase)) return AbstractIcon.FromStream(source);
        using StreamReader svg = new(source);
        return SvgIcon.FromXml(svg.ReadToEnd());
    }

    private static Bitmap Render(IIcon icon, IconsSkin skin, Size size, Color substrate, int padding, Func<IconContext, IconContext>? treatment) {
        ArgumentOutOfRangeException.ThrowIfNegative(padding);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(size.Width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(size.Height);
        Bitmap bitmap = new(checked(size.Width + padding * 2), checked(size.Height + padding * 2), PixelFormat.Format32bppRgba);
        try {
            using Graphics graphics = new(bitmap);
            graphics.Clear(Colors.Transparent);
            graphics.AntiAlias = true;
            Context context = Context.CreateFromBitmap(bitmap, graphics);
            IconContext drawing = new(context, new RectangleF(padding, padding, size.Width, size.Height), substrate, skin.Palette, skin.ColourFilter);
            icon.Draw(treatment is { } apply ? apply(drawing) : drawing);
            return bitmap;
        }
        catch {
            bitmap.Dispose();
            throw;
        }
    }
}
