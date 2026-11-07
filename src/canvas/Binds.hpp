#pragma once

#include "../includes.hpp"
#include "Canvas.hpp"

namespace InfiniteCanvas {

    // no programmatic binds: panning is handled directly through the cancellable
    // input.mouse.button / input.mouse.move events in CCanvasPlugin, which is more
    // reliable than a bind (it survives keybind registry clears on config reload and
    // does not conflict with user binds).
}
