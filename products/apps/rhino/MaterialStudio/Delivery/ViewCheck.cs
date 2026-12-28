using MaterialStudio.Editing;
using Rasm.Drafting;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport.Pages;
using Rhino;
using Rhino.Display;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewedMaterial(MaterialResolution Found, MaterialResolution Ready) {
    internal Key Key => new Key.Named(string.Join('|', Found.Pictures)).Under(Item.KeyOf(Found.Material));

    private int Needed(TexelAllowance allowance) => Ready.Enough(allowance) switch { var size => int.Max(size.Width, size.Height) };

    internal double Narrower(TexelAllowance allowance) => (double)Ready.Held.Width / Needed(allowance);

    internal bool CanNarrow(StudioState state, TexelAllowance allowance)
        => Ready.Forms && !Ready.IsFine(allowance) && state.Materials.Find(entry => entry.Id == Ready.Material).Bind(static entry => entry.Finish).Exists(static finish => !finish.IsMapped);

    internal string Told(StudioState state, TexelAllowance allowance) {
        string found = string.Create(LocalText.Culture, $"{Found.Coarse(allowance):P0} of the picture was coarser than a pixel");
        return (Ready.Forms, Ready.IsFine(allowance), CanNarrow(state, allowance)) switch {
            (true, true, _) => string.Create(LocalText.Culture, $"{found}. Formed again at {Ready.Held.Width:N0} texels, from {Found.Held.Width:N0}, and fine enough now."),
            (true, false, true) => string.Create(LocalText.Culture,
                $"{found}. It has {Ready.Held.Width:N0} texels and needs {Needed(allowance):N0}. A repeat of {state.Units.Format(Ready.Width * Quantities.Exact(Narrower(allowance)))} is fine enough with what it has."),
            (true, false, false) => string.Create(LocalText.Culture, $"{found}. It has {Ready.Held.Width:N0} texels and needs {Needed(allowance):N0}."),
            (false, _, _) when Ready.Design.IsSome => string.Create(LocalText.Culture,
                $"{found}. The maps of this wall are {Ready.Held.Width:N0} by {Ready.Held.Height:N0} texels and this view needs {Ready.Enough(allowance).Width:N0} by {Ready.Enough(allowance).Height:N0}. More texels in its design form them finer, up to {Building.Forming.Side:N0} on the longer side."),
            (false, _, _) => string.Create(LocalText.Culture,
                $"{found}. Its images are {Ready.Held.Width:N0} by {Ready.Held.Height:N0} pixels and this view needs {Ready.Enough(allowance).Width:N0} by {Ready.Enough(allowance).Height:N0}. Only larger images help."),
        };
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ViewCheck {
    private const double Unseen = 0.001;

    private static readonly Guid s_darkroom = new("b5bac151-510d-4dc3-9f2d-14526e39d793");
    private static readonly Guid s_finishing = new("4ec27339-5b71-4c7e-91f0-86a34cf050d3");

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
                Note = row.Told(state, Allowance(state)),
                Actions = [
                    Row.Run<ViewedMaterial>("Narrow the Repeat", held => Narrowed(state, held)) with {
                        Shown = held => held.CanNarrow(state, Allowance(state)),
                        Help = "Forms less of the material at the same size, so the pattern comes back sooner across the wall.",
                    },
                ],
            },
        },
        Row.Run<StudioState>("Render", static state => Rendered(state)) with {
            Help = "Renders with the renderer this model uses. Darkroom opens on the picture when it is installed.",
        }) { Name = "Render", Shown = static state => !state.Materials.IsEmpty };

    private static TexelAllowance Allowance(StudioState state) => new(state.Bench.Delivery.Most) { Share = Unseen };

    // --- [CHECK]

    private static IO<Seq<SceneView>> Seen(RhinoDoc doc, int density)
        => IO.lift(() => Optional(doc.Views.ActiveView as RhinoPageView)).OnMainThread.Bind(active => active.Match(
            Some: page => from extent in Layouts.Extent(page)
                          from print in IO.lift(PagePrint.Validated(extent, new PrintPaper(extent.Width, extent.Height), DrawingScale.Full, density))
                          from views in SceneView.Printed(doc, page, print)
                          select views,
            None: () => SceneView.Of(doc, new RenderJob()).Map(static view => Seq(view))));

    private static IO<Unit> Checked(StudioState state) {
        TexelAllowance allowance = Allowance(state);
        return from views in Seen(state.Document, state.Bench.Delivery.Density)
               from rows in MaterialResolution.Read(state.Document, views)
               let coarse = rows.Filter(row => !row.IsFine(allowance)).Strict()
               from ready in MaterialResolution.Prepare(state.Document, allowance, coarse)
               let viewed = coarse.Zip(ready, static (found, now) => new ViewedMaterial(found, now)).Strict()
               from kept in state.Bring(bench => bench with { Delivery = bench.Delivery with { Viewed = Some(viewed) } })
               from told in Notice.Tell(viewed.Count(row => !row.Ready.IsFine(allowance)) switch {
                   0 => $"{rows.Count} materials are fine enough for this view, {viewed.Count} of them formed again.",
                   var left => $"{left} of {rows.Count} materials stay coarser than a pixel in this view. Material Studio lists them under Send.",
               })
               select told;
    }

    private static IO<Unit> Narrowed(StudioState state, ViewedMaterial row)
        => from found in Calls.Of(() => state.Document.RenderMaterials.Find(row.Ready.Material)).OnMainThread
           from material in IO.lift(() => Conversions.Cast<DesignMaterial>(found, row.Ready.Material))
           from changed in Commits.Commit(state.Document, "Narrow the Repeat", material.Binding.Change(finish => finish with {
               Placed = Some(finish.Width * Quantities.Exact(row.Narrower(Allowance(state)))),
           }).Map(static _ => unit)).OnMainThread
           from again in Checked(state)
           select again;

    // --- [RENDER]

    private static IO<Unit> Rendered(StudioState state)
        => from rendered in new RenderJob().Run(state.Document, static _ => unitIO)
           from darkroom in InstalledPlugIns.Exists(s_darkroom)
           from shown in when(darkroom.IsSome, new HostPanel(s_finishing).Show(state.Document)).As()
           select shown;
}
