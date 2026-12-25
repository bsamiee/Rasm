#include "graphics/effects/simulation/combustion.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void combustion(Grid_output output [[texture(0)]],
    Grid_output reaction [[texture(1)]],
    const Grid_cells quantity [[texture(2)]],
    constant combustion_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Burning burning = burned(step, Burning_gas::of(metal::max(quantity.read(index), 0.0F)));
    output.write(burning.gas.packed(), index);
    reaction.write(float4(burning.dilation, burning.released, 0.0F, 0.0F), index);
}
