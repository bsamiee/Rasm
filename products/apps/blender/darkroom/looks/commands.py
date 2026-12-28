"""Film stocks, looks of the color configuration and saved ones, tone response and LUT export."""

from typing import Annotated, Final

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_file_export
import bpy
import msgspec

from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import EditorRegion, Panel
from rasm.compositing.color.baking import ColorChain, LutExport
from rasm.compositing.effects.color.display import encoding, view_transform
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.effects.film.stocks import FilmStock, STOCKS
from rasm.compositing.looks import LookFiles
from rasm.compositing.panels.formation import FormationLooks
from rasm.compositing.panels.tone_response import ToneResponse
from rasm.datablocks.rna.structs import context_member
from rasm.image_data.color import ConfigView, UserConfig
from rasm.image_data.registration import ConfigCommands
from rasm.rasters.color.film import Film
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Identifier

from ..catalog import effect_chain, tones

# --- [VALUES] ---------------------------------------------------------------------------

TONE_KINDS: Final[frozenset[Identifier]] = frozenset(row.kind for row in tones)

# --- [TYPES] ----------------------------------------------------------------------------


class FilmStockChoice(bpy.types.PropertyGroup):
    """Negative and print stock the picture is developed on."""

    stock: Annotated[str, bpy.props.EnumProperty(name="Film Stock", description="Negative and print stock the Film Stock effect starts from", items=tuple((name, name, "") for name in STOCKS))]


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(FilmStockChoice, icon="RENDER_ANIMATION")
def apply_film_stock(call: Call[FilmStockChoice]) -> Outcome[OperatorResult]:
    """Develop the picture on the selected negative and print stock, in place of any other tone mapper."""
    chosen = call.properties.stock

    def applied(scene: bpy.types.Scene, record: FilmStock) -> Outcome[OperatorResult]:
        return effect_chain.commands.on(call.addon, scene).place(Entry(record)).map(lambda _: Finished(reports=(("INFO", f"Developed on {chosen}"),)))

    return combined(context_member(call.context, bpy.types.Scene), FilmStock.of(STOCKS[chosen])).bind(applied)


# --- [COMPOSITION] ----------------------------------------------------------------------

film_install: Final = ConfigCommands(
    config=UserConfig(views=tuple(ConfigView(name=name, description=f"{name} negative printed and projected", transform=stock.transform, space=Film.space) for name, stock in STOCKS.items()))
)
formation: Final = FormationLooks(tile=effect_chain.tiles.icon)
look_files: Final = LookFiles(chain=effect_chain)
colors: Final = ColorChain(catalog=effect_chain.catalog, forming=view_transform, preview=effect_chain.tiles.preview)
lut_export: Final = LutExport(chain=colors, viewed=TONE_KINDS)
tone_response: Final = ToneResponse(chain=msgspec.structs.replace(colors, kinds=TONE_KINDS | {view_transform.kind}), encoding=encoding)
declarations: Final = (
    lut_export,
    tone_response,
    tone_response.header_row(),
    look_files,
    formation,
    Append(target=TOPBAR_MT_file_export, items=(Button(lut_export.baking, text="Color LUT (.cube, .clf)"), Button(lut_export.strip_baking))),
    Panel(
        key="image_formation",
        items=(
            Layout.row(*(Button(OperatorCall(apply_film_stock, {"stock": name}), text=name) for name in STOCKS), align=True),
            formation.gallery,
            Panel(
                key="ocio_config_export",
                title="System OCIO Config Export",
                items=(Layout.row(Button(film_install.installing), Button(lut_export.installing), Button(film_install.removing), align=True),),
                default_closed=True,
            ),
        ),
        default_closed=True,
        at=(EditorRegion.under(RENDER_PT_color_management),),
    ),
)
