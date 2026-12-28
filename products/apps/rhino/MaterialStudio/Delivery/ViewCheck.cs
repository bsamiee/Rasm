using MaterialStudio.Editing;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Pages;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.Display;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewedMaterial(MaterialResolution Found, MaterialResolution Ready) {
    internal Key Key => new Key.Named(string.Join('|', Found.Pictures)).Under(Item.KeyOf(Found.Material));

    private int Needed => int.Max(Ready.Enough.Width, Ready.Enough.Height);

    internal double Narrower => (double)Ready.Held.Width / Needed;

    internal bool CanNarrow(StudioState state)
        => Ready.Forms && !Ready.IsFine && state.Materials.Find(entry => entry.Id == Ready.Material).Bind(static entry => entry.Finish).Exists(static finish => !finish.IsMapped);

    internal string Told(StudioState state) {
        (string Name, MessageValue Value) found = ("found", LocalText.Write("{share, number, percent} of the picture was coarser than a pixel", ("share", Found.Coarse)));
        Seq<(string Name, MessageValue Value)> sizes = [
            found, ("width", Ready.Held.Width), ("height", Ready.Held.Height), ("across", Ready.Enough.Width), ("up", Ready.Enough.Height), ("needed", Needed),
        ];
        return (Ready.Forms, Ready.IsFine, CanNarrow(state)) switch {
            (true, true, _) => LocalText.Write("{found}. Formed again at {width, number} texels, from {before, number}, and fine enough now.", sizes.Add(("before", Found.Held.Width))),
            (true, false, true) => LocalText.Write("{found}. It has {width, number} texels and needs {needed, number}. A repeat of {repeat} is fine enough with what it has.",
                sizes.Add(("repeat", state.Units.Format(Ready.Width * Quantities.Exact(Narrower))))),
            (true, false, false) => LocalText.Write("{found}. It has {width, number} texels and needs {needed, number}.", sizes),
            (false, _, _) when Ready.Design.IsSome => LocalText.Write(
                "{found}. The maps of this wall are {width, number} by {height, number} texels and this view needs {across, number} by {up, number}. More texels in its design form them finer, up to {most, number} on the longer side.",
                sizes.Add(("most", Building.Side))),
            (false, _, _) => LocalText.Write("{found}. Its images are {width, number} by {height, number} pixels and this view needs {across, number} by {up, number}. Only larger images help.", sizes),
        };
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ViewCheck {
    private const double Unseen = 0.001;

    private static readonly Guid s_darkroom = new Guid(0xb5bac151, 0x510d, 0x4dc3, 0x9f, 0x2d, 0x14, 0x52, 0x6e, 0x39, 0xd7, 0x93);
    private static readonly Guid s_finishing = new Guid(0x4ec27339, 0x5b71, 0x4c7e, 0x91, 0xf0, 0x86, 0xa3, 0x4c, 0xf0, 0x50, 0xd3);

    internal static Group<StudioState> Rows { get; } = new(
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Most) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(1d)) }) with {
            Name = "Most texels in a repeat",
            Presets = [("4K", 4_096), ("8K", 8_192), ("16K", 16_384)],
            Help = "Twice as many take four times the memory and time.",
        },
        Row.Run<StudioState>("Check This View", static state => Checked(state)) with {
            Help = "Finds the materials whose detail is coarser than a pixel of the render, or than a dot of the sheet in a layout, and forms them finer. One undo takes it back.",
        },
        Row.Each<StudioState, ViewedMaterial>("Coarse at the last check", static state => state.Bench.Delivery.Viewed) with {
            Ordered = false,
            Removable = false,
            Shown = static state => state.Bench.Delivery.Viewed.Exists(static rows => !rows.IsEmpty),
            Identity = Some<Func<ViewedMaterial, Key>>(static row => row.Key),
            Face = static (state, row) => new Item<ViewedMaterial>(row.Found.Name) {
                Note = row.Told(state),
                Actions = [
                    Row.Run<ViewedMaterial>("Narrow the Repeat", held => Narrowed(state, held)) with {
                        Shown = held => held.CanNarrow(state),
                        Help = "Forms less of the material at the same size, so the pattern comes back sooner across the wall.",
                    },
                ],
            },
        },
        Row.Run<StudioState>("Render", static state => from rendered in new RenderJob().Run(state.Document, static _ => unitIO)
                                                       from darkroom in InstalledPlugIns.Find(s_darkroom)
                                                       from shown in when(darkroom.IsSome, new HostPanel(s_finishing).Show(state.Document)).As()
                                                       select shown) with {
            Help = "Renders with the renderer this model uses. Darkroom opens on the picture when it is installed.",
        }) { Name = "Render", Shown = static state => !state.Materials.IsEmpty };

    // --- [CHECK]

    private static IO<Seq<SceneView>> Seen(RhinoDoc doc, int density)
        => IO.lift(() => Optional(doc.Views.ActiveView as RhinoPageView)).OnMainThread.Bind(active => active.Match(
            Some: page => from extent in Layouts.Extent(page)
                          from print in IO.lift(PagePrint.Validated(new PrintPaper(extent.Width, extent.Height), density))
                          from views in SceneView.Printed(doc, page, print)
                          select views,
            None: () => SceneView.Of(doc, new RenderJob()).Map(static view => Seq(view))));

    private static IO<Unit> Checked(StudioState state)
        => from views in Seen(state.Document, state.Bench.Delivery.Density)
           from rows in MaterialResolution.Read(state.Document, views, share: Unseen)
           let coarse = rows.Filter(static row => !row.IsFine).Strict()
           from ready in MaterialResolution.Prepare(state.Document, state.Bench.Delivery.Most, coarse)
           let viewed = coarse.Zip(ready, static (found, now) => new ViewedMaterial(found, now)).Strict()
           from kept in state.Bring(bench => bench with { Delivery = bench.Delivery with { Viewed = Some(viewed) } })
           from told in Notice.Tell(viewed.Count(static row => !row.Ready.IsFine) switch {
               0 => LocalText.Write("{all, plural, one {{all, number} material is} other {{all, number} materials are}} fine enough for this view, {again, number} formed again.", ("all", rows.Count), ("again", viewed.Count)),
               var left => LocalText.Write("{left, plural, one {{left, number} material stays} other {{left, number} materials stay}} coarser than a pixel in this view, of {all, number}. Material Studio lists them under Send.",
                   ("left", left), ("all", rows.Count)),
           })
           select told;

    private static IO<Unit> Narrowed(StudioState state, ViewedMaterial row)
        => from found in Calls.Of(() => state.Document.RenderMaterials.Find(row.Ready.Material)).OnMainThread
           from material in IO.lift(() => Conversions.Cast<DesignMaterial>(found, row.Ready.Material))
           from changed in Commits.Commit(state.Document, "Narrow the Repeat", material.Binding.Change(finish => finish with {
               Placed = Some(finish.Width * Quantities.Exact(row.Narrower)),
           }).Map(static _ => unit)).OnMainThread
           from again in Checked(state)
           select again;

    // --- [RENDER]


}
