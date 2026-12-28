#include "captions.hpp"

#include <array>
#include <optional>

#include "lettering.hpp"
#include "rhino/widgets/lists/evaluations.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto measured(std::optional<Caption>& held, const Caption_key& caption) -> const Run& {
    return current(held, caption, [](const Caption_key& key) {
        return measure(std::array{Word{.text = key.text, .font = key.style->font}}, *key.rows, *key.style, key.measures[0], key.measures[1]);
    }).run;
}

}
