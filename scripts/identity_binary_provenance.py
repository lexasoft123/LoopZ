"""Reject developer-only seams in shipped executables, without executing them."""

import argparse
from pathlib import Path

DRIVER_MARKERS = (b"--identity-drive", b"loopzIdentityDiagnosticDriver", b"diagnosticResume")
FAULT_MARKERS = (b"identityContextWrite", b"injected journal write failure")


def verify(editor, helper, diagnostic=False):
    editor_bytes, helper_bytes = Path(editor).read_bytes(), Path(helper).read_bytes()
    present = [marker for marker in DRIVER_MARKERS if marker in editor_bytes]
    if diagnostic:
        if b"--identity-drive" not in present:
            raise ValueError("Diagnostic editor has no identity driver")
    elif present:
        raise ValueError("Release editor contains the identity diagnostic driver")
    if any(marker in helper_bytes for marker in (*DRIVER_MARKERS, *FAULT_MARKERS)):
        raise ValueError("Production helper contains a diagnostic or fault-injection seam")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("editor", type=Path)
    parser.add_argument("helper", type=Path)
    parser.add_argument("--diagnostic", action="store_true")
    args = parser.parse_args()
    verify(args.editor, args.helper, args.diagnostic)


if __name__ == "__main__":
    main()
