#include "combustion.h"
#include "graphics/shading/kernel.h"
#include "graphics/simulation/domain.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void combustion(Grid_output output [[texture(0)]], Grid_output reaction [[texture(1)]], const Grid_cells quantity [[texture(2)]], constant combustion_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const float4 held = metal::max(quantity.read(index), 0.0F);
    const Burning burning = burned(step, Burning_gas::of(held));
    output.write(dithered(burning.gas.packed(), as_type<uint4>(held) ^ index.xyzx), index);
    reaction.write(float4(burning.dilation, burning.released, 0.0F, 0.0F), index);
}
