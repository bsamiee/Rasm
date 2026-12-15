#include "rhino/viewport/views.h"

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::viewport {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content) noexcept {
    return values::boundary(values::borrowed(content), [view] { return values::view_of(view).transform([](CRhinoView& found) static { return (__bridge void*)found.OSXView(); }); });
}

}
