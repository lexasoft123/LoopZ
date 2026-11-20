#pragma once
#include <cmath>
#include <cstdint>
#include <numbers>
#include <span>

namespace loopz::macos {
// Isolated consent source only, -80 dBFS, distinct frequencies in each channel.
inline float applicationCaptureTestSample(uint64_t frame, double rate, unsigned channel) noexcept {
    return static_cast<float>(0.0001 * std::sin(2 * std::numbers::pi * (channel ? 1601.0 : 997.0) *
                                                static_cast<double>(frame) / rate));
}
// Control thread after stopping the tap. A callback, tap object or nonzero
// arbitrary audio is insufficient: both expected spectral components must fit.
inline bool applicationCaptureKnownSignal(std::span<const float> samples, double rate) noexcept {
    if (!std::isfinite(rate) || rate < 8000 || rate > 192000 || samples.size() % 2)
        return false;
    const size_t window = static_cast<size_t>(rate / 4);
    if (samples.size() / 2 < window)
        return false;
    for (size_t start = 0; start + window <= samples.size() / 2; start += window) {
        bool matched = true;
        for (unsigned channel = 0; channel < 2; ++channel) {
            double real = 0, imag = 0, power = 0;
            for (size_t index = 0; index < window; ++index) {
                const double value = samples[2 * (start + index) + channel];
                if (!std::isfinite(value))
                    return false;
                const double angle =
                    2 * std::numbers::pi * (channel ? 1601.0 : 997.0) * index / rate;
                real += value * std::cos(angle);
                imag += value * std::sin(angle);
                power += value * value;
            }
            const double amplitude = 2 * std::hypot(real, imag) / window;
            const double expectedPower = amplitude * amplitude / 2;
            matched = matched && amplitude > 0.00005 && amplitude < 0.00015 && power / window > 0 &&
                      expectedPower / (power / window) > 0.9;
        }
        if (matched)
            return true;
    }
    return false;
}
} // namespace loopz::macos
