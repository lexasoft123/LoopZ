// The production install-probe logic (makeProductionInstallationProbe, installationJSON),
// compiled UNCHANGED, with the factory that probes the real installation renamed.
// denied_edges.mm defines the real name to hard-exit 70.
#define productionInstallationProbe smokeUnreachableProductionInstallationProbe
#include "../../../native/platform/macos/desktop/installation_setup.mm"
