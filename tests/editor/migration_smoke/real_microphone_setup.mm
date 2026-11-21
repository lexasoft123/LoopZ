// The production consent decoder and request builder (makeMigrationConsentRequest,
// decodeMigrationConsent, decodeMicrophoneSetup), compiled UNCHANGED, with only the two
// production factories that launch the Engine renamed. Nothing can reach them by their
// real names: denied_edges.mm defines those names to hard-exit 70 instead. The renamed
// bodies are dead code, and everything they would call to launch (sessionCommand,
// productionSessionHost) is also a denial.
#define productionMigrationConsentRequest smokeUnreachableProductionMigrationConsentRequest
#define productionMicrophoneSetup smokeUnreachableProductionMicrophoneSetup
#include "../../../native/platform/macos/desktop/microphone_setup.mm"
