#pragma once
#include <cmath>
#include <cstdint>
#include <stdexcept>

enum class ForceMode : uint32_t { Sampled, Direct, Hybrid, Native };
struct ForceConfig {
    ForceMode mode = ForceMode::Sampled;
    uint32_t samples = 3000;
    float theta = 0.75f;
    uint32_t leaf = 24;
    uint32_t depth = 16;
    bool controlled = false;
    bool diagnostics = false;
    bool showTree = false;
    bool valid() const {
        return uint32_t(mode) <= uint32_t(ForceMode::Native) &&
            samples >= 1 && samples <= 1000000 &&
            std::isfinite(theta) && theta >= 0 && theta <= 2 &&
            leaf >= 1 && leaf <= 256 && depth <= 24;
    }
};
inline const char* forceName(ForceMode mode) {
    switch (mode) {
        case ForceMode::Sampled: return "Stratified";
        case ForceMode::Direct: return "Direct";
        case ForceMode::Hybrid: return "Barnes-Hut (hybrid)";
        case ForceMode::Native: return "Barnes-Hut (GPU)";
    }
    return "";
}
