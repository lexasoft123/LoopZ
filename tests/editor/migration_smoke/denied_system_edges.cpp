// Process-launch and Core Audio entry points, DENIED for the migration smoke binary.
//
// Defining these symbols in the executable makes every reference from code LINKED INTO this
// binary (the production adapters, the engine runtime's capture code, the helper
// implementation) bind here instead of to the system library, so reaching one ends the
// process with exit status 70 before any real action. The stubs take no arguments and
// never return, so their prototypes need not match the real ones.
//
// Enforced: calls made by code linked into this executable. NOT enforced: calls made by
// system frameworks inside the process (WebKit, Foundation, AppKit): two-level namespace
// binding keeps those on the system implementations. check_denied_imports.py (ctest
// loopz-webkit-migration-smoke-denials) fails if the binary imports a launch or hardware
// Audio entry point that is not listed here.
[[noreturn]] void smokeEdgeDenied(const char* what);

extern "C" {
#define SMOKE_DENY(name)                                                                           \
    [[noreturn]] void name(void) {                                                                 \
        smokeEdgeDenied(#name);                                                                    \
    }
// Process launch.
SMOKE_DENY(posix_spawn)
SMOKE_DENY(posix_spawnp)
// Core Audio hardware, device, tap, aggregate-device and audio-unit entry points.
SMOKE_DENY(AudioObjectGetPropertyData)
SMOKE_DENY(AudioObjectGetPropertyDataSize)
SMOKE_DENY(AudioObjectSetPropertyData)
SMOKE_DENY(AudioObjectHasProperty)
SMOKE_DENY(AudioObjectIsPropertySettable)
SMOKE_DENY(AudioObjectAddPropertyListener)
SMOKE_DENY(AudioObjectAddPropertyListenerBlock)
SMOKE_DENY(AudioObjectRemovePropertyListener)
SMOKE_DENY(AudioObjectRemovePropertyListenerBlock)
SMOKE_DENY(AudioDeviceCreateIOProcID)
SMOKE_DENY(AudioDeviceDestroyIOProcID)
SMOKE_DENY(AudioDeviceStart)
SMOKE_DENY(AudioDeviceStop)
SMOKE_DENY(AudioHardwareCreateAggregateDevice)
SMOKE_DENY(AudioHardwareDestroyAggregateDevice)
SMOKE_DENY(AudioHardwareCreateProcessTap)
SMOKE_DENY(AudioHardwareDestroyProcessTap)
SMOKE_DENY(AudioComponentFindNext)
SMOKE_DENY(AudioComponentInstanceNew)
SMOKE_DENY(AudioComponentInstanceDispose)
SMOKE_DENY(AudioOutputUnitStart)
SMOKE_DENY(AudioOutputUnitStop)
SMOKE_DENY(AudioUnitInitialize)
SMOKE_DENY(AudioUnitUninitialize)
SMOKE_DENY(AudioUnitGetProperty)
SMOKE_DENY(AudioUnitSetProperty)
SMOKE_DENY(AudioUnitRender)
#undef SMOKE_DENY
}
