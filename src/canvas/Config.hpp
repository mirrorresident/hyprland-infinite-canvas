#pragma once

#include "../includes.hpp"

namespace InfiniteCanvas {

    void registerAnimationNode();

    // plugin config values, registered under plugin:infinitecanvas:*
    struct SPluginConfig {
        SP<Config::Values::CBoolValue> autoEnable;
        SP<Config::Values::CBoolValue> clampPanning;
        SP<Config::Values::CFloatValue> edgeMargin; // fraction of monitor size
    };

    extern SP<SPluginConfig> g_config;

    void registerConfigValues(HANDLE handle);
}
