"""One place that decides whether an identifier belongs to LoopZ.

ACCEPTED identities are always both generations - the frozen legacy com.lexasoft.loopz* record and
the io.s-dev.loopz* target - whichever set LOOPZ_IDENTITY_SET selects. The selected (active) set
only decides what is written or signed: canonical_* map either generation to it.
"""

import re

import loopz_identities as ids

ACTIVE_DEVICE_PREFIX = ids.CORE_AUDIO_DEVICE_UID_PREFIX
LEGACY_DEVICE_PREFIX = ids.LEGACY_DEVICE_PREFIX
ACTIVE_ID_PREFIX = ids.PREFIX_PREFIX
LEGACY_ID_PREFIX = ids.LEGACY_PREFIX_PREFIX
TARGET_DEVICE_PREFIX = ids.MECHANICAL_TARGET["CORE_AUDIO_DEVICE_UID_PREFIX"]
TARGET_ID_PREFIX = ids.TARGET["PREFIX_PREFIX"]
SINGLE_DEVICE_UIDS = (
    ids.LEGACY_AUDIO_FEASIBILITY_V1,
    ids.MECHANICAL_TARGET["CORE_AUDIO_LEGACY_DEVICE_UID"],
)


def _unique(*values):
    return tuple(dict.fromkeys(values))


def has_loopz_device_prefix(uid):
    """Either generation's per-device UID prefix (this includes the model UID)."""
    return isinstance(uid, str) and uid.startswith((LEGACY_DEVICE_PREFIX, TARGET_DEVICE_PREFIX))


def is_loopz_device_uid(uid):
    """A per-device UID of either generation or the original single-device UID."""
    return isinstance(uid, str) and (uid in SINGLE_DEVICE_UIDS or has_loopz_device_prefix(uid))


def canonical_device_uid(uid):
    """Rewrite a LoopZ device UID of either generation to the active (written) generation."""
    if not isinstance(uid, str):
        return uid
    for prefix in (LEGACY_DEVICE_PREFIX, TARGET_DEVICE_PREFIX):
        if uid.startswith(prefix):
            return ACTIVE_DEVICE_PREFIX + uid[len(prefix) :]
    return uid


def canonical_loopz_uid(uid):
    """As canonical_device_uid, and also maps the original single-device UID."""
    if uid in SINGLE_DEVICE_UIDS:
        return ids.CORE_AUDIO_LEGACY_DEVICE_UID
    return canonical_device_uid(uid)


def same_device_uid(first, second):
    return canonical_device_uid(first) == canonical_device_uid(second)


def is_engine_bundle_id(identifier):
    return identifier in (ids.LEGACY_ENGINE, ids.TARGET["BUNDLES_ENGINE"])


def is_loopz_model_uid(uid):
    """The routing driver's model UID of either generation (not the original driver's)."""
    return uid in (ids.LEGACY_DEVICE_MODEL_V2, ids.MECHANICAL_TARGET["CORE_AUDIO_MODEL_UID"])


def is_loopz_bundle_id(identifier):
    """The root itself (the editor application) or anything below either generation's root."""
    if not isinstance(identifier, str):
        return False
    return any(
        identifier == prefix[:-1] or identifier.startswith(prefix)
        for prefix in (LEGACY_ID_PREFIX, TARGET_ID_PREFIX)
    )


def _pairs(prefix):
    for name in sorted(ids.LEGACY_MAP):
        if name.startswith(prefix):
            yield name[len(prefix) :].lower(), _unique(
                ids.ACTIVE[name], ids.LEGACY["LEGACY_" + ids.LEGACY_MAP[name]], ids.TARGET[name]
            )


def component_kind(identifier):
    """The JSON "bundles" key (for example "engine") that names identifier, or None."""
    for kind, values in _pairs("BUNDLES_"):
        if identifier in values:
            return kind
    return None


def _lookup(prefix, kind):
    return dict(_pairs(prefix)).get(kind, ())


def launchd_labels(kind):
    """Active-then-legacy launchd labels for a JSON launchd_labels key."""
    return _lookup("LAUNCHD_LABELS_", kind)


def launchd_plist_names(kind):
    return _lookup("LAUNCHD_PLISTS_", kind)


def mach_service_names(kind):
    return _lookup("MACH_SERVICES_", kind)


def counterpart(identifier, toward_legacy):
    """The other generation's identifier for a LoopZ one (None if it is not one). Same rule as the
    generator and the C++ helper: the target root is the legacy editor id; "<root>.x" maps to
    "<other root>.x"."""
    source, destination = (
        (TARGET_ID_PREFIX, LEGACY_ID_PREFIX)
        if toward_legacy
        else (LEGACY_ID_PREFIX, TARGET_ID_PREFIX)
    )
    if identifier == TARGET_ID_PREFIX[:-1]:
        return ids.LEGACY_EDITOR if toward_legacy else None
    if identifier == ids.LEGACY_EDITOR:
        return None if toward_legacy else TARGET_ID_PREFIX[:-1]
    if identifier.startswith(source):
        return destination + identifier[len(source) :]
    return None


def pin_clause(identifier):
    """Code-signing identifier clause for a LoopZ identifier: the given (active) identity first,
    then its legacy and target forms, so peers of either generation are accepted."""
    values = _unique(
        identifier,
        counterpart(identifier, True) or identifier,
        counterpart(identifier, False) or identifier,
    )
    parts = [f'identifier "{value}"' for value in values]
    return parts[0] if len(parts) == 1 else "(" + " or ".join(parts) + ")"


def id_prefix_pattern():
    """Regex source matching either generation's LoopZ identifier prefix ("<root>.")."""
    return (
        "(?:" + "|".join(re.escape(prefix) for prefix in (LEGACY_ID_PREFIX, TARGET_ID_PREFIX)) + ")"
    )


def is_single_device_uid(uid):
    return uid in SINGLE_DEVICE_UIDS


def identifier_pin(name):
    """Code-signing identifier clause for the JSON identity `name` accepting both generations."""
    return ids.pin(name)
