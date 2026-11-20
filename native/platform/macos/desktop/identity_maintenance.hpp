// Included inside audio_maintenance.mm's private namespace. This is a separate
// journal/plan from Engine-location maintenance; neither resumes the other's plan.
fs::path identityAccountReceipt(const fs::path& home) {
    return support / "identity-account-receipts" / (home.filename().string() + ".plist");
}
bool identityAccountDataCommitted(const fs::path& home, uid_t uid) {
    const auto receipt = identityAccountReceipt(home);
    if (!fs::exists(receipt))
        return false;
    validateInstalledEntry(receipt, false, 0);
    NSDictionary* record = plist(receipt);
    return [record[@"version"] isEqual:@2] && [record[@"uid"] isEqual:@(uid)] &&
           [record[@"home"] isEqual:text(home)];
}
bool identityHasLegacyAccountData(const fs::path& home) {
    if (fs::exists(home / "Library/Preferences/" LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE ".plist"))
        return true;
    for (const auto* name : {"routes.json", "routes.json.backup"}) {
        const auto path = home / "Library/Application Support/LoopZ" / name;
        if (!fs::exists(path))
            continue;
        NSData* data = boundedData(path, kMaximumRouteFileBytes);
        decodeRouteDocumentJSON(std::string(static_cast<const char*>(data.bytes), data.length));
        NSDictionary* document = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![document isEqual:identityMappedSettings(document)])
            return true;
    }
    return false;
}
bool legacyIdentityProcess(pid_t pid) {
    SecCodeRef code = nullptr;
    SecRequirementRef requirement = nullptr;
    NSString* expected = @"anchor apple generic and identifier \"" LOOPZ_ID_LEGACY_ENGINE
                          "\" and certificate leaf[subject.OU] = \"" LOOPZ_ID_TEAM_ID
                          "\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists";
    auto status = SecRequirementCreateWithString((__bridge CFStringRef)expected, kSecCSDefaultFlags,
                                                 &requirement);
    if (status == errSecSuccess)
        status = SecCodeCopyGuestWithAttributes(
            nullptr,
            (__bridge CFDictionaryRef)
                @{(__bridge NSString*)kSecGuestAttributePid : @(pid)},
            kSecCSDefaultFlags, &code);
    CFDictionaryRef information = nullptr;
    if (status == errSecSuccess)
        status = SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &information);
    const bool legacyIdentifier =
        information &&
        [((__bridge NSDictionary*)information)[(__bridge NSString*)kSecCodeInfoIdentifier]
            isEqual:@LOOPZ_ID_LEGACY_ENGINE];
    if (information)
        CFRelease(information);
    if (status == errSecSuccess && legacyIdentifier)
        status = SecCodeCheckValidity(code, kSecCSStrictValidate, requirement);
    else if (status == errSecSuccess)
        status = errSecCSReqFailed;
    if (code)
        CFRelease(code);
    if (requirement)
        CFRelease(requirement);
    if (status == errSecSuccess)
        return true;
    if (status == errSecCSReqFailed || status == errSecCSUnsigned)
        return false;
    struct proc_bsdinfo info{};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) &&
        (errno == ESRCH || errno == ENOENT))
        return false;
    throw std::runtime_error("identity-account-scan-unavailable");
}
IdentityMaintenanceSources identityMaintenanceSources() {
    if (fixture)
        return fixture->identitySources;
    IdentityMaintenanceSources sources;
    sources.accounts = [] {
        std::vector<IdentityMaintenanceAccount> result;
        setpwent();
        struct End {
            ~End() {
                endpwent();
            }
        } end;
        while (true) {
            errno = 0;
            const auto* user = getpwent();
            if (!user) {
                require(!errno, "identity-account-scan-unavailable");
                break;
            }
            if (user->pw_uid >= 501 && user->pw_uid != static_cast<uid_t>(-2)) {
                require(user->pw_name && user->pw_dir && fs::path(user->pw_dir).is_absolute(),
                        "identity-account-scan-unavailable");
                result.push_back({user->pw_uid, user->pw_name, user->pw_dir});
            }
        }
        return result;
    };
    sources.processes = [] {
        const int bytes = proc_listpids(PROC_ALL_PIDS, 0, nullptr, 0);
        require(bytes > 0, "identity-account-scan-unavailable");
        std::vector<pid_t> pids(static_cast<size_t>(bytes) / sizeof(pid_t) + 256);
        const int count = proc_listpids(PROC_ALL_PIDS, 0, pids.data(),
                                        static_cast<int>(pids.size() * sizeof(pid_t)));
        require(count > 0 && static_cast<size_t>(count) < pids.size() * sizeof(pid_t),
                "identity-account-scan-unavailable");
        pids.resize(static_cast<size_t>(count) / sizeof(pid_t));
        return pids;
    };
    sources.processOwner = [](pid_t pid) -> std::optional<uid_t> {
        struct proc_bsdinfo info{};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info))
            return info.pbi_uid;
        if (errno == ESRCH || errno == ENOENT)
            return std::nullopt;
        throw std::runtime_error("identity-account-scan-unavailable");
    };
    sources.account = [](uid_t uid) -> std::optional<IdentityMaintenanceAccount> {
        struct passwd storage{};
        struct passwd* user = nullptr;
        std::array<char, 16384> buffer{};
        require(!getpwuid_r(uid, &storage, buffer.data(), buffer.size(), &user) && user &&
                    user->pw_name && user->pw_dir && fs::path(user->pw_dir).is_absolute(),
                "identity-account-scan-unavailable");
        return IdentityMaintenanceAccount{uid, user->pw_name, user->pw_dir};
    };
    sources.processCandidate = [](pid_t pid) {
        std::array<char, PROC_PIDPATHINFO_MAXSIZE> path{};
        const bool hasPath = proc_pidpath(pid, path.data(), static_cast<uint32_t>(path.size())) > 0;
        const int pathError = errno;
        SecCodeRef code = nullptr;
        CFDictionaryRef information = nullptr;
        auto status = SecCodeCopyGuestWithAttributes(
            nullptr,
            (__bridge CFDictionaryRef)
                @{(__bridge NSString*)kSecGuestAttributePid : @(pid)},
            kSecCSDefaultFlags, &code);
        if (status == errSecSuccess)
            status = SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &information);
        id identifier =
            information
                ? ((__bridge NSDictionary*)information)[(__bridge NSString*)kSecCodeInfoIdentifier]
                : nil;
        const bool hasIdentifier =
            status == errSecSuccess && [identifier isKindOfClass:NSString.class];
        const bool legacyIdentifier = hasIdentifier && [identifier isEqual:@LOOPZ_ID_LEGACY_ENGINE];
        if (information)
            CFRelease(information);
        if (code)
            CFRelease(code);
        // Reading identity metadata is not strict validation. Unrelated changed
        // or invalid applications are ignored, and renamed legacy executables
        // still match their identifier. An unreadable known Engine remains a
        // candidate so its identity failure is handled conservatively below.
        if (hasIdentifier)
            return legacyIdentifier;
        if (hasPath)
            return fs::path(path.data()).filename() == "LoopZ Engine";
        if (pathError == ESRCH || pathError == ENOENT)
            return false;
        throw std::runtime_error("identity-account-scan-unavailable");
    };
    sources.legacyProcess = [](pid_t pid) {
        return legacyIdentityProcess(pid);
    };
    return sources;
}
// Live identities are enumerated by UID, independently of /Users folder names
// and home locations. Filesystem anomalies are inventory warnings only because
// they cannot hide a live UID; failures of OS identity reads defer admission.
bool otherAccountLegacyActive(uid_t consoleUid, const fs::path& currentHome,
                              NSMutableArray* warnings = nil, NSMutableArray* dormant = nil,
                              NSMutableArray* active = nil) {
    const auto sources = identityMaintenanceSources();
    bool legacyActive = false;
    try {
        require(sources.accounts && sources.processes && sources.processOwner && sources.account &&
                    sources.processCandidate && sources.legacyProcess,
                "identity-account-scan-unavailable");
        auto users = sources.accounts();
        std::set<uid_t> runningUids;
        for (const auto pid : sources.processes()) {
            if (pid <= 0)
                continue;
            const auto owner = sources.processOwner(pid);
            if (!owner || *owner < 501 || *owner == consoleUid || *owner == static_cast<uid_t>(-2))
                continue;
            auto known = std::find_if(users.begin(), users.end(), [&](const auto& user) {
                return user.uid == *owner;
            });
            if (known == users.end()) {
                const auto user = sources.account(*owner);
                require(user && user->uid == *owner && user->home.is_absolute(),
                        "identity-account-scan-unavailable");
                users.push_back(*user);
            }
            if (sources.processCandidate(pid) && sources.legacyProcess(pid))
                runningUids.insert(*owner);
        }
        std::set<uid_t> absentJobUids;
        for (const auto& user : users) {
            if (user.uid == consoleUid)
                continue;
            require(!user.name.empty() && user.home.is_absolute(),
                    "identity-account-scan-unavailable");
            bool running = runningUids.contains(user.uid);
            const auto sessionJob =
                user.home / "Library/Application Support/LoopZ/Session/engine.plist";
            if (!running && fs::exists(user.home) && fs::exists(fs::symlink_status(sessionJob))) {
                // A malformed definition still needs the liveness query; only a
                // valid target definition can skip the legacy job lookup.
                bool legacyJob = true; // An unreadable definition cannot hide a loaded legacy job.
                try {
                    legacyJob =
                        [plist(sessionJob)[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL];
                } catch (...) {
                    if (warnings)
                        [warnings addObject:text(user.home)];
                }
                if (legacyJob && !absentJobUids.contains(user.uid)) {
                    const auto loaded = command(
                        {"/bin/launchctl", "print",
                         "gui/" + std::to_string(user.uid) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL},
                        false);
                    const bool absentService =
                        (loaded.exitCode == 3 || loaded.exitCode == 113) &&
                        loaded.output.find("Could not find service") != std::string::npos;
                    const bool absentDomain =
                        loaded.exitCode == 112 &&
                        loaded.output.find("Could not find domain") != std::string::npos;
                    require(loaded.exitCode == 0 || absentService || absentDomain,
                            "identity-account-scan-unavailable");
                    running = loaded.exitCode == 0;
                    if (running)
                        runningUids.insert(user.uid);
                    else
                        absentJobUids.insert(user.uid);
                }
            }
            if (running) {
                legacyActive = true;
                if (active)
                    [active addObject:@(user.name.c_str())];
                continue;
            }
            try {
                const auto job =
                    user.home / "Library/Application Support/LoopZ/Session/engine.plist";
                bool legacyFiles = false;
                if (fs::exists(fs::symlink_status(job))) {
                    NSDictionary* definition = plist(job);
                    legacyFiles = [definition[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL];
                    if (!legacyFiles &&
                        (![definition[@"Label"]
                             isEqual:@LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION] ||
                         !accountJobUses(definition, preferred)))
                        throw std::runtime_error("Unknown account job");
                }
                legacyFiles = identityHasLegacyAccountData(user.home) || legacyFiles;
                if (legacyFiles && dormant)
                    [dormant addObject:@(user.name.c_str())];
            } catch (...) {
                if (warnings)
                    [warnings addObject:text(user.home)];
            }
        }
        // Preserve diagnostic coverage for odd on-disk entries, without using
        // those entries as an authority for who is logged in.
        if (warnings) {
            try {
                for (const auto& entry : fs::directory_iterator(accounts))
                    if (entry.path() != currentHome && entry.path().filename() != ".localized" &&
                        std::none_of(users.begin(), users.end(), [&](const auto& user) {
                            return user.home == entry.path();
                        }))
                        [warnings addObject:text(entry.path())];
            } catch (...) {
                [warnings addObject:text(accounts)];
            }
        }
        return legacyActive;
    } catch (...) {
        throw std::runtime_error("identity-account-scan-unavailable");
    }
}
NSDictionary* identityAccountPending(Session& session, NSString* code, bool legacyRetained = true) {
    NSMutableDictionary* result = [identityPending(code, legacyRetained) mutableCopy];
    NSMutableArray* active = [NSMutableArray array];
    try {
        otherAccountLegacyActive(session.uid, session.home, nil, nil, active);
    } catch (...) {
        result[@"identityAccountScanUnavailable"] = @YES;
    }
    result[@"otherAccountsLegacyActive"] = active;
    return result;
}
void saveIdentityRecord(const fs::path& directory, NSDictionary* record) {
    NSData* data = [NSPropertyListSerialization dataWithPropertyList:record
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    require(data && data.length <= 32 * 1024 * 1024, "Invalid identity recovery context.");
    const auto temporary =
        directory / (".context-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
    const int fd =
        open(temporary.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    require(fd >= 0, "Identity recovery context could not be created.");
    const auto count = write(fd, data.bytes, data.length);
    const bool saved = count == static_cast<ssize_t>(data.length) && !fsync(fd);
    close(fd);
    require(saved, "Identity recovery context could not be saved.");
    fs::rename(temporary, directory / "context.plist");
    syncAudioTree(directory / "context.plist");
    const int parent = open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    const bool durable = parent >= 0 && !fsync(parent);
    if (parent >= 0)
        close(parent);
    require(durable, "Identity recovery context directory could not be saved.");
}
NSDictionary* identityDaemon(bool old, bool bridge = false) {
    return @{
        @"AssociatedBundleIdentifiers" :
            @[ old ? @LOOPZ_ID_LEGACY_EDITOR : @LOOPZ_ID_TARGET_BUNDLES_EDITOR ],
        @"Label" : bridge ? @LOOPZ_ID_LEGACY_BRIDGE
        : old             ? @LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL
                          : @LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON,
        @"ProgramArguments" : @[
            text(support / (bridge ? "loopz-broker" : "loopz-routing-broker")),
            @"--engine-requirement", pin(@LOOPZ_ID_TARGET_BUNDLES_ENGINE)
        ],
        @"MachServices" : @{
            (bridge ? @LOOPZ_ID_LEGACY_BRIDGE
             : old  ? @LOOPZ_ID_LEGACY_ROUTING_BRIDGE
                    : @LOOPZ_ID_TARGET_MACH_SERVICES_ROUTING_AUDIO_SERVER_PLUGIN) : @YES
        },
        @"KeepAlive" : @YES,
        @"RunAtLoad" : @YES,
        @"ProcessType" : @"Background",
        @"ThrottleInterval" : @3
    };
}
bool legacyIdentityDaemon(NSDictionary* value, bool bridge) {
    if (![value isKindOfClass:NSDictionary.class])
        return false;
    for (NSString* requirement in @[
             pin(@LOOPZ_ID_TARGET_BUNDLES_ENGINE), pin(@LOOPZ_ID_LEGACY_ENGINE),
             @LOOPZ_ID_P1_ENGINE_REQUIREMENT
         ]) {
        NSMutableDictionary* expected = [identityDaemon(true, bridge) mutableCopy];
        expected[@"ProgramArguments"] = @[
            text(support / (bridge ? "loopz-broker" : "loopz-routing-broker")),
            @"--engine-requirement", requirement
        ];
        if ([value isEqual:expected])
            return true;
        [expected removeObjectForKey:@"AssociatedBundleIdentifiers"];
        if ([value isEqual:expected])
            return true;
    }
    // Prototype bridge jobs pinned exact signed Engine/checker cdhashes. Accept
    // only that frozen shape; independently verify the signed broker below.
    if (bridge) {
        NSArray* arguments = value[@"ProgramArguments"];
        if (![arguments isKindOfClass:NSArray.class] || arguments.count != 5)
            return false;
        for (NSUInteger index : {2u, 4u}) {
            NSString* identifier =
                index == 2 ? @LOOPZ_ID_LEGACY_ENGINE : @LOOPZ_ID_LEGACY_INSTALL_CHECK;
            NSString* pattern = [NSString
                stringWithFormat:@"^identifier \"%@\" and cdhash H\"[a-f0-9]{40}\"$",
                                 [NSRegularExpression escapedPatternForString:identifier]];
            if (![arguments[index] isKindOfClass:NSString.class] ||
                [arguments[index] rangeOfString:pattern options:NSRegularExpressionSearch]
                        .location != 0)
                return false;
        }
        NSMutableDictionary* expected = [identityDaemon(true, true) mutableCopy];
        [expected removeObjectForKey:@"AssociatedBundleIdentifiers"];
        expected[@"ProgramArguments"] = @[
            text(support / "loopz-broker"), @"--engine-requirement", arguments[2],
            @"--control-requirement", arguments[4]
        ];
        return [value isEqual:expected];
    }
    return false;
}
bool identityLoaded(const std::string& label, const fs::path& path, NSDictionary* definition) {
    const auto status = command({"/bin/launchctl", "print", label}, false);
    if (status.exitCode) {
        require((status.exitCode == 3 || status.exitCode == 113) &&
                    status.output.find("Could not find service") != std::string::npos,
                "An identity migration job could not be inspected.");
        return false;
    }
    require(definition != nil, "An unknown job occupies a LoopZ identity.");
    NSString* output = [[NSString alloc] initWithBytes:status.output.data()
                                                length:status.output.size()
                                              encoding:NSUTF8StringEncoding];
    NSMutableArray* lines = [NSMutableArray array];
    for (NSString* line in [output componentsSeparatedByString:@"\n"])
        [lines
            addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
    NSArray* args = definition[@"ProgramArguments"];
    require([args isKindOfClass:NSArray.class] && args.count &&
                [lines containsObject:[@"path = " stringByAppendingString:text(path)]] &&
                [lines containsObject:[@"program = " stringByAppendingString:args[0]]],
            "A foreign job occupies a LoopZ identity.");
    const auto first = [lines indexOfObject:@"arguments = {"];
    require(first != NSNotFound && first + args.count + 1 < lines.count,
            "The loaded identity job has invalid arguments.");
    for (NSUInteger i = 0; i < args.count; ++i)
        require([lines[first + i + 1] isEqual:args[i]], "The loaded identity job changed.");
    require([lines[first + args.count + 1] isEqual:@"}"], "Unexpected identity job arguments.");
    return true;
}
void stopIdentityJob(const std::string& label, const fs::path& path, NSDictionary* definition) {
    if (identityLoaded(label, path, definition)) {
        command({"/bin/launchctl", "bootout", label});
        require(!identityLoaded(label, path, definition), "The old identity job did not stop.");
    }
}
void writeIdentityStage(const fs::path& path, id value, bool json = false) {
    NSData* data =
        json ? [NSJSONSerialization dataWithJSONObject:value
                                               options:NSJSONWritingSortedKeys
                                                 error:nil]
             : [NSPropertyListSerialization dataWithPropertyList:value
                                                          format:NSPropertyListBinaryFormat_v1_0
                                                         options:0
                                                           error:nil];
    require(data && [data writeToFile:text(path) atomically:YES] && !chmod(path.c_str(), 0600),
            "Identity migration settings could not be staged.");
}
int identityAccountDirectory(const fs::path& path, uid_t uid) {
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    require(fd >= 0, "The account directory is unavailable.");
    for (const auto& part : path.relative_path()) {
        const int next = openat(fd, part.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        struct stat info{};
        const bool safe = next >= 0 && !fstat(next, &info) && S_ISDIR(info.st_mode) &&
                          (info.st_uid == 0 || info.st_uid == uid) &&
                          (!(info.st_mode & 0022) || (fixture && (info.st_mode & S_ISVTX)));
        close(fd);
        if (!safe) {
            if (next >= 0)
                close(next);
            throw std::runtime_error("The account directory is unsafe.");
        }
        fd = next;
    }
    return fd;
}

void requireIdentityDirectory(const fs::path& path) {
    struct stat info{};
    require(!lstat(path.c_str(), &info) && S_ISDIR(info.st_mode) && info.st_uid == installOwner() &&
                (info.st_mode & 0777) == 0700,
            "Unsafe identity recovery directory.");
}
void cleanIdentityOrphans(const fs::path& directory) {
    if (fs::exists(directory) && !fs::exists(directory / "maintenance.plist")) {
        requireIdentityDirectory(directory);
        for (const auto& entry : fs::directory_iterator(directory)) {
            NSString* leaf = text(entry.path().filename());
            if ([leaf hasPrefix:@".maintenance-"] && leaf.length > 13 &&
                [[NSUUID alloc] initWithUUIDString:[leaf substringFromIndex:13]]) {
                // Old user-owned graphs can remain inside a root-owned workspace
                // after journal cleanup. remove_all removes, never follows links.
                requireIdentityDirectory(entry.path());
                fs::remove_all(entry.path());
            }
        }
    }
}
void writeIdentityAccountReceipt(const fs::path& home, uid_t uid, NSDictionary* options = nil) {
    const auto path = identityAccountReceipt(home);
    if (!fs::exists(path.parent_path())) {
        require(fs::create_directory(path.parent_path()), "Account receipt directory unavailable.");
        require(!chmod(path.parent_path().c_str(), 0700), "Unsafe account receipt directory.");
    }
    validateInstalledEntry(path.parent_path(), false, 0);
    writeIdentityStage(
        path, @{
            @"version" : @2,
            @"home" : text(home),
            @"uid" : @(uid),
            @"loginChoice" : options[@"loginChoice"] ?: @"off",
            @"consentWaived" : options[@"consentWaived"] ?: @{}
        });
    syncAudioTree(path);
}
// Fixed root-only targets: a receipt cannot supply paths to privileged readers.
std::vector<fs::path> identityMachineTargets() {
    return {support / "loopz-routing-broker",
            support / "loopz-config",
            support / "loopz-routing-install-check",
            support / "routing-service.json",
            daemon,
            preferred,
            driver,
            daemon.parent_path() / LOOPZ_ID_LEGACY_ROUTING_PLIST,
            daemon.parent_path() / LOOPZ_ID_LEGACY_BRIDGE_PLIST,
            support / "loopz-broker"};
}
bool identityMachineRecordShapeValid(NSDictionary* record) {
    NSArray* digests = record[@"digests"];
    if (![record[@"version"] isEqual:@1] || ![record[@"time"] isKindOfClass:NSDate.class] ||
        ![digests isKindOfClass:NSArray.class] || digests.count != identityMachineTargets().size())
        return false;
    for (NSUInteger i = 0; i < digests.count; ++i) {
        NSString* hash = digests[i];
        if (![hash isKindOfClass:NSString.class] ||
            (i < 7 ? hash.length != 64 : hash.length != 0) ||
            [hash
                rangeOfCharacterFromSet:[[NSCharacterSet
                                            characterSetWithCharactersInString:@"0123456789abcdef"]
                                            invertedSet]]
                    .location != NSNotFound)
            return false;
    }
    return true;
}
bool identityMachineRecordValid(NSDictionary* record) {
    const auto targets = identityMachineTargets();
    NSArray* digests = record[@"digests"];
    if (!identityMachineRecordShapeValid(record))
        return false;
    for (size_t i = 0; i < targets.size(); ++i) {
        validateInstalledEntry(targets[i], false, 0);
        if (![digests[i] isEqual:@(audioTreeDigest(targets[i]).c_str())])
            return false;
    }
    for (const auto& [path, identifier] : std::array<std::pair<fs::path, NSString*>, 5>{
             {{targets[0], @LOOPZ_ID_TARGET_BUNDLES_ROUTING_BROKER},
              {targets[1], @LOOPZ_ID_TARGET_BUNDLES_CONFIG},
              {targets[2], @LOOPZ_ID_TARGET_ROUTING_INSTALL_CHECK},
              {preferred, @LOOPZ_ID_TARGET_BUNDLES_ENGINE},
              {driver, @LOOPZ_ID_TARGET_BUNDLES_DRIVER_COMBINED}}})
        verify(path, identifier, false, true);
    return [plist(daemon) isEqual:identityDaemon(false)];
}
bool identityMachineMigrated() {
    const auto receipt = support / "identity-machine-receipt.plist";
    try {
        if (!targetIdentityBuild || !fs::exists(receipt))
            return false;
        validateInstalledEntry(receipt, false, 0);
        return identityMachineRecordValid(plist(receipt));
    } catch (...) {
        return false;
    }
}
void writeIdentityMachineReceipt(const std::vector<AudioInstallEntry>& plan, NSArray* committed) {
    require([committed isKindOfClass:NSArray.class] && committed.count == plan.size(),
            "Invalid committed identity digests.");
    NSMutableArray* digests = [NSMutableArray array];
    for (const auto& path : identityMachineTargets()) {
        const auto entry = std::find_if(plan.begin(), plan.end(), [&](const auto& item) {
            return item.target == path;
        });
        require(entry != plan.end(), "Incomplete machine identity plan.");
        [digests addObject:committed[static_cast<size_t>(entry - plan.begin())]];
    }
    NSDictionary* record = @{@"version" : @1, @"time" : NSDate.date, @"digests" : digests};
    require(identityMachineRecordValid(record),
            "The committed target identity could not be verified.");
    const auto receipt = support / "identity-machine-receipt.plist";
    writeIdentityStage(receipt, record);
    syncAudioTree(receipt);
}
// Later ordinary target updates renew proof from their own committed journal.
// Without this, a legitimate new target version would invalidate its predecessor's receipt.
bool refreshIdentityMachineReceipt(const std::vector<AudioInstallEntry>& plan) {
    try {
        const auto receipt = support / "identity-machine-receipt.plist";
        if (!targetIdentityBuild || !fs::exists(receipt))
            return false;
        validateInstalledEntry(receipt, false, 0);
        require(identityMachineRecordShapeValid(plist(receipt)),
                "Invalid machine identity receipt.");
        NSDictionary* journal = plist(support / "maintenance.plist");
        require([journal[@"phase"] isEqual:@"committed"], "The target repair has not committed.");
        NSMutableArray* hashes = [journal[@"new"] mutableCopy];
        require([hashes isKindOfClass:NSMutableArray.class] && hashes.count == plan.size(),
                "Invalid committed target repair digests.");
        auto complete = plan;
        for (const auto& target : identityMachineTargets())
            if (std::none_of(complete.begin(), complete.end(), [&](const auto& entry) {
                    return entry.target == target;
                })) {
                complete.push_back({{}, target});
                [hashes addObject:@""];
            }
        writeIdentityMachineReceipt(complete, hashes);
        return true;
    } catch (const AudioMaintenanceInterruption&) {
        throw;
    } catch (const std::exception& error) {
        AppLog::shared().warn("helper",
                              std::string("Target repair committed; machine proof not renewed: ") +
                                  error.what());
        return false;
    }
}
fs::path identityAccountFinalization(const fs::path& home) {
    return support / "identity-account-finalization" / (home.filename().string() + ".plist");
}
NSArray* identityRequiredConsent(Session& session);
NSDictionary* identityEffectiveWaivers(Session& session, NSArray* required);
void recordIdentityAccountFinalization(Session& session, NSDictionary* targetJob, bool loaded) {
    const auto path = identityAccountFinalization(session.home);
    if (!fs::exists(path.parent_path())) {
        require(fs::create_directory(path.parent_path()), "Account finalization unavailable.");
        require(!chmod(path.parent_path().c_str(), 0700), "Unsafe account finalization directory.");
    }
    requireIdentityDirectory(path.parent_path());
    NSMutableDictionary* pending = [@{
        @"version" : @1,
        @"uid" : @(session.uid),
        @"home" : text(session.home),
        @"loaded" : @(loaded)
    } mutableCopy];
    if (targetJob)
        pending[@"job"] = targetJob;
    if (session.identityRequest) {
        NSMutableDictionary* choices = [session.identityRequest mutableCopy];
        choices[@"consentWaived"] =
            identityEffectiveWaivers(session, identityRequiredConsent(session));
        pending[@"request"] = choices;
    }
    writeIdentityStage(path, pending);
    syncAudioTree(path);
}
NSDictionary* identityAccountCommand(Session& session, const fs::path& snapshot, NSString* action,
                                     bool defaultsOnly = false) {
    defaultsOnly = defaultsOnly || session.identityRequest != nil;
    NSString* commandAction = defaultsOnly ? [action stringByAppendingString:@"-defaults"] : action;
    if (fixture)
        return fixture->identityAccount(commandAction);
    // Snapshot execution is safe for defaults, not SMAppService registration.
    NSDictionary* result =
        dictionary(session
                       .userCommand({(snapshot / "LoopZ.app/Contents/MacOS/LoopZ").string(),
                                     "--identity-account",
                                     [[action stringByAppendingString:@"-defaults"] UTF8String]})
                       .output);
    return result;
}
NSDictionary* finishIdentityAccountCommit(Session& session, const fs::path& snapshot, gid_t group) {
    NSMutableDictionary* result = [@{
        @"ok" : @YES,
        @"identityMigrated" : @YES,
        @"identityMachineMigrated" : @YES,
        @"targetIdentityVerified" : @YES
    } mutableCopy];
    const auto pending = identityAccountFinalization(session.home);
    try {
        validateInstalledEntry(pending, false, 0);
        NSDictionary* record = plist(pending);
        require([record[@"version"] isEqual:@1] && [record[@"uid"] isEqual:@(session.uid)] &&
                    [record[@"home"] isEqual:text(session.home)],
                "Account finalization mismatch.");
        if (record[@"request"]) {
            session.identityRequest = record[@"request"];
            result[@"loginChoice"] = session.identityRequest[@"loginChoice"] ?: @"off";
            result[@"consentWaived"] = session.identityRequest[@"consentWaived"] ?: @{};
        }
        const auto targetLabel =
            std::string("system/") + LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON;
        if (!identityLoaded(targetLabel, daemon, identityDaemon(false)))
            command({"/bin/launchctl", "bootstrap", "system", daemon.string()});
        require(identityLoaded(targetLabel, daemon, identityDaemon(false)),
                "The committed target broker did not load.");
        NSDictionary* job = record[@"job"];
        if (job) {
            if (!fs::exists(session.job)) {
                const int fd = identityAccountDirectory(session.job.parent_path(), session.uid);
                const auto source = snapshot / "finalized-identity-job.plist";
                try {
                    writeIdentityStage(source, job);
                    require(!chown(source.c_str(), session.uid, group),
                            "The target session owner could not be restored.");
                    syncAudioTree(source);
                    require(
                        !renameat(AT_FDCWD, source.c_str(), fd, session.job.filename().c_str()) &&
                            !fsync(fd),
                        "The target session definition could not be restored.");
                } catch (...) {
                    close(fd);
                    throw;
                }
                close(fd);
            }
            require([plist(session.job) isEqual:job], "The committed session definition changed.");
            const auto label = session.domain + "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION;
            if ([record[@"loaded"] isEqual:@YES]) {
                if (!identityLoaded(label, session.job, job))
                    session.userCommand(
                        {"/bin/launchctl", "bootstrap", session.domain, session.job.string()});
                require(identityLoaded(label, session.job, job),
                        "The committed target session did not load.");
            }
        }
        NSDictionary* account = identityAccountCommand(session, snapshot, @"commit");
        if (![account[@"ok"] isEqual:@YES]) {
            [result addEntriesFromDictionary:account];
            return result;
        }
        writeIdentityAccountReceipt(session.home, session.uid, session.identityRequest);
        fs::remove(pending);
    } catch (const AudioMaintenanceInterruption&) {
        throw;
    } catch (...) {
        [result
            addEntriesFromDictionary:identityAccountPending(session, @"account-finish-required")];
    }
    return result;
}
// Required kinds are derived from the saved graph/runtime, never from a waiver.
NSArray* identityRequiredConsent(Session& session) {
    if (session.identityConsentRequired)
        return session.identityConsentRequired;
    bool microphone =
        [session.expected[@"runtime"][@"permissions"][@"microphone"] isEqual:@"authorized"];
    for (NSDictionary* device in session.expected[@"document"][@"devices"])
        for (NSDictionary* binding in device[@"bindings"])
            microphone = microphone || [binding[@"kind"] isEqual:@"input-device"];
    NSMutableArray* kinds = [NSMutableArray array];
    if (microphone)
        [kinds addObject:@"microphone"];
    if (applicationCaptureDocument(session.expected[@"document"]))
        [kinds addObject:@"application-capture"];
    return kinds;
}
NSDictionary* identityEffectiveWaivers(Session& session, NSArray* required) {
    NSMutableDictionary* result = [NSMutableDictionary dictionary];
    for (NSString* kind in required)
        if ([session.identityRequest[@"consentWaived"][kind] isEqual:@YES])
            result[kind] = @YES;
    return result;
}
NSDictionary* identityConsentPreflight(Session& session, NSArray* required) {
    NSDictionary* evidence = session.identityRequest[@"consent"];
    // Old fixture callers predate the request contract. Production never launches
    // an Engine child of the helper to infer another process's TCC grant.
    if (!session.identityRequest && fixture && fixture->identityConsent) {
        NSDictionary* old = fixture->identityConsent();
        evidence = @{
            @"microphone" : old[@"microphone"] ?: @"unverified",
            @"application-capture" : old[@"applicationCapture"] ?: @"unverified"
        };
    }
    NSDictionary* waived = identityEffectiveWaivers(session, required);
    NSMutableArray* missing = [NSMutableArray array];
    NSMutableArray* unverifiable = [NSMutableArray array];
    for (NSString* kind in required) {
        if ([waived[kind] isEqual:@YES])
            continue;
        if (!session.expectedJob)
            [unverifiable addObject:kind];
        if (!session.expectedJob || ![evidence[kind] isEqual:@"authorized"])
            [missing addObject:kind];
    }
    if (!missing.count)
        return nil;
    NSMutableDictionary* pending = [identityPending(@"consent-reprompt-expected") mutableCopy];
    pending[@"preMigrationConsentRequired"] = @YES;
    pending[@"requiredConsent"] = missing;
    pending[@"detail"] = @"Allow LoopZ Engine to use the required audio sources, or explicitly "
                         @"continue without access for each kind.";
    if (unverifiable.count) {
        pending[@"consentWaiverRequired"] = @YES;
        pending[@"requiredConsentWaivers"] = unverifiable;
        pending[@"detail"] = @"This account has no audio session to verify access. Choose whether "
                             @"to continue without access for each listed kind.";
    }
    return pending;
}
// Read status through the target editor-control service of the loaded session.
// WP5 may enrich this runtime permission contract. Missing/unverified values
// fail closed; helper-spawned --permission-status is never authoritative.
void identityRecheckConsent(Session& session, NSArray* required) {
    NSDictionary* waived = identityEffectiveWaivers(session, required);
    bool needsCheck = false;
    for (NSString* kind in required)
        needsCheck = needsCheck || ![waived[kind] isEqual:@YES];
    if (!needsCheck) {
        if (session.expectedJob)
            require(identityLoaded(session.label, session.job, session.expectedJob),
                    "The account target session did not remain loaded.");
        return;
    }
    if (![session.expectedJob[@"Label"] isEqual:@LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION] ||
        !identityLoaded(session.label, session.job, session.expectedJob))
        throw EngineConsentLost("consent-reprompt-expected: target session unavailable");
    NSDictionary* state = nil;
    try {
        const auto reply = session.userCommand(
            {"/Applications/LoopZ.app/Contents/MacOS/LoopZ", "--routing-status"}, false);
        state = reply.exitCode ? nil : dictionary(reply.output);
    } catch (const std::exception&) {
        throw EngineConsentLost("consent-reprompt-expected: target session evidence unavailable");
    }
    if (!validRestoreStatus(state) || ![state[@"runtime"][@"started"] isEqual:@YES])
        throw EngineConsentLost("consent-reprompt-expected: target session evidence unavailable");
    for (NSString* kind in required) {
        if ([waived[kind] isEqual:@YES])
            continue;
        const bool authorized =
            [kind isEqual:@"microphone"]
                ? [state[@"runtime"][@"permissions"][@"microphone"] isEqual:@"authorized"]
                : [state[@"runtime"][@"permissions"][@"applicationCapture"]
                      isEqual:@"authorized"] &&
                      applicationCaptureRestored(state);
        if (!authorized)
            throw EngineConsentLost("consent-reprompt-expected");
    }
}
void publishIdentityAccountOwner(const AudioInstallEntry& entry, uid_t uid, gid_t group) {
    const int file = openat(entry.targetDirectory, entry.target.filename().c_str(),
                            O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    struct stat info{};
    const auto changeOwner = [&] {
        if (fixture && fixture->identityOwnershipChange)
            fixture->identityOwnershipChange();
        return !fchown(file, uid, group);
    };
    const bool owned = file >= 0 && !fstat(file, &info) && S_ISREG(info.st_mode) &&
                       info.st_nlink == 1 && changeOwner() && !fsync(file);
    if (file >= 0)
        close(file);
    require(owned, "The account graph ownership could not be preserved.");
}
// Only the console account after verified machine commit. The P3 per-account
// journal now publishes its session definition with its graphs, without shared
// component changes. Editor-owned BTM steps consume the recorded login choice.
NSDictionary* preparePassiveIdentityAccount(Session& session, const fs::path& snapshot,
                                            gid_t group) {
    require(identityMachineMigrated(),
            "Account finish requires a verified machine identity receipt.");
    const auto base = support / "identity-account-data";
    const auto directory = base / session.home.filename();
    for (const auto& path : {base, directory}) {
        if (!fs::exists(path)) {
            require(fs::create_directory(path), "Account data staging unavailable.");
            require(!chmod(path.c_str(), 0700), "Unsafe account data directory.");
        }
        requireIdentityDirectory(path);
    }
    cleanIdentityOrphans(directory);
    const auto context = directory / "context.plist";
    if (!fs::exists(context) && identityAccountDataCommitted(session.home, session.uid) &&
        (!fs::exists(session.job) ||
         [plist(session.job)[@"Label"] isEqual:@LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION]))
        return @{@"ok" : @YES, @"accountDataMigrated" : @YES};
    const auto accountDirectory = session.home / "Library/Application Support/LoopZ";
    if (!fs::exists(accountDirectory)) {
        NSDictionary* prepared = identityAccountCommand(session, snapshot, @"prepare", true);
        if (![prepared[@"ok"] isEqual:@YES])
            return prepared;
    }
    const int fd = identityAccountDirectory(accountDirectory, session.uid);
    struct Close {
        int fd;
        ~Close() {
            close(fd);
        }
    } lease{fd};
    const int jobFd = fs::exists(session.job.parent_path())
                          ? identityAccountDirectory(session.job.parent_path(), session.uid)
                          : -1;
    Close jobLease{jobFd};
    NSMutableDictionary* record = fs::exists(context) ? [plist(context) mutableCopy] : nil;
    if (record) {
        require([record[@"uid"] isEqual:@(session.uid)] &&
                    [record[@"home"] isEqual:text(session.home)],
                "Account data recovery mismatch.");
        const bool olderRequest = !record[@"request"];
        NSMutableDictionary* choices = [record[@"request"] mutableCopy] ?: [session.identityRequest mutableCopy] ?: [NSMutableDictionary dictionary];
        bool choicesChanged = olderRequest;
        if (session.identityRequest[@"loginChoice"] &&
            ![choices[@"loginChoice"] isEqual:session.identityRequest[@"loginChoice"]]) {
            choices[@"loginChoice"] = session.identityRequest[@"loginChoice"];
            choicesChanged = true;
        }
        if (session.identityRequest[@"consentWaived"]) {
            choices[@"consentWaived"] = session.identityRequest[@"consentWaived"];
            choicesChanged = true;
        }
        if (choicesChanged) {
            record[@"request"] = choices;
            saveIdentityRecord(directory, record);
        }
        session.identityRequest = choices;
        if (olderRequest)
            checkpoint("identity-data-request-upgraded");
        require(record[@"job"] || !fs::exists(session.job),
                "An older account data journal cannot adopt a new session definition.");
    } else {
        session.inspect();
        require(
            !session.loaded &&
                !identityLoaded(session.domain + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL, session.job,
                                nil) &&
                !identityLoaded(session.domain + "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION,
                                session.job, nil),
            "Quit LoopZ audio in this account before finishing its update.");
        if (fs::exists(accountDirectory / "routes.json")) {
            NSData* bytes = boundedData(accountDirectory / "routes.json", kMaximumRouteFileBytes);
            decodeRouteDocumentJSON(
                std::string(static_cast<const char*>(bytes.bytes), bytes.length));
            session.expected = @{
                @"document" : [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil],
                @"runtime" : @{}
            };
        }
        if (NSDictionary* pending =
                identityConsentPreflight(session, identityRequiredConsent(session)))
            return pending;
        record = [@{
            @"uid" : @(session.uid),
            @"home" : text(session.home),
            @"routes" : @(fs::exists(accountDirectory / "routes.json")),
            @"backup" : @(fs::exists(accountDirectory / "routes.json.backup")),
            @"job" : @(fs::exists(session.job)),
            @"request" : session.identityRequest ?: @{}
        } mutableCopy];
        if (session.expected)
            record[@"state"] = session.expected;
        if (session.expectedJob)
            record[@"oldJob"] = session.expectedJob;
        saveIdentityRecord(directory, record);
        checkpoint("identity-data-snapshot");
    }
    session.expected = record[@"state"];
    session.expectedJob = record[@"oldJob"];
    NSArray* required = identityRequiredConsent(session);
    const auto restoreConsentContext = [&] {
        if (!record[@"state"]) {
            NSDictionary* document = @{@"devices" : @[]};
            if (fs::exists(accountDirectory / "routes.json")) {
                NSData* bytes =
                    boundedData(accountDirectory / "routes.json", kMaximumRouteFileBytes);
                decodeRouteDocumentJSON(
                    std::string(static_cast<const char*>(bytes.bytes), bytes.length));
                document = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
            }
            session.expected = @{@"document" : document, @"runtime" : @{}};
            record[@"state"] = session.expected;
            saveIdentityRecord(directory, record);
            checkpoint("identity-data-state-upgraded");
        }
        required = identityRequiredConsent(session);
        return identityConsentPreflight(session, required);
    };
    NSMutableDictionary* targetJob = [session.migratedJob() mutableCopy];
    if (targetJob) {
        targetJob[@"Label"] = @LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION;
        targetJob[@"MachServices"] = @{@LOOPZ_ID_TARGET_MACH_SERVICES_EDITOR_CONTROL : @YES};
    }
    const auto selectTarget = [&] {
        require(targetJob && [plist(session.job) isEqual:targetJob],
                "The account target session definition changed.");
        session.selectJob(targetJob);
    };
    require(![record[@"job"] isEqual:@YES] || jobFd >= 0,
            "The account session directory is unavailable.");
    std::vector<AudioInstallEntry> plan;
    for (NSString* key in @[ @"routes", @"backup", @"job" ]) {
        if (![record[key] isEqual:@YES])
            continue;
        const auto path = [key isEqual:@"job"]
                              ? session.job
                              : accountDirectory / ([key isEqual:@"routes"] ? "routes.json"
                                                                            : "routes.json.backup");
        plan.push_back({snapshot / (std::string("account-") + key.UTF8String), path,
                        [key isEqual:@"job"] ? jobFd : fd, true});
    }
    if (!plan.empty()) {
        AudioInstallTransaction transaction(directory, plan, [&](const char* phase, size_t index) {
            if (std::string_view(phase) == "committed") {
                checkpoint("identity-data-committed-before-observed");
                record[@"committed"] = @YES;
                saveIdentityRecord(directory, record);
            }
            checkpoint(
                ("identity-data-" + std::string(phase) + "-" + std::to_string(index)).c_str());
        });
        if (fs::exists(directory / "maintenance.plist")) {
            const bool committed =
                [plist(directory / "maintenance.plist")[@"phase"] isEqual:@"committed"];
            if (session.isLoaded())
                session.pause();
            transaction.recover(
                [](size_t) {
                    return false;
                },
                [&] {
                    record[@"committed"] = @YES;
                    saveIdentityRecord(directory, record);
                    checkpoint("identity-data-commit-observed");
                });
            if (committed)
                record[@"committed"] = @YES;
            else {
                record[@"committed"] = @NO;
                saveIdentityRecord(directory, record);
            }
        }
        if (NSDictionary* pending = restoreConsentContext())
            return pending;
        if (![record[@"committed"] isEqual:@YES]) {
            NSDictionary* result = identityAccountCommand(session, snapshot, @"prepare", true);
            if (![result[@"ok"] isEqual:@YES])
                return result;
            checkpoint("identity-data-defaults-prepared");
            for (const auto& entry : plan) {
                validateInstalledEntry(entry.target, true, session.uid);
                if (entry.target == session.job) {
                    writeIdentityStage(entry.source, targetJob);
                } else {
                    NSData* bytes = boundedData(entry.target, kMaximumRouteFileBytes);
                    decodeRouteDocumentJSON(
                        std::string(static_cast<const char*>(bytes.bytes), bytes.length));
                    writeIdentityStage(
                        entry.source,
                        identityMappedSettings(
                            [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil]),
                        true);
                }
            }
            transaction.prepare();
            transaction.promote();
            checkpoint("identity-data-before-ownership");
            for (const auto& entry : plan)
                publishIdentityAccountOwner(entry, session.uid, group);
            if ([record[@"job"] isEqual:@YES]) {
                selectTarget();
                session.savedRoutes = audioTreeDigest(accountDirectory / "routes.json");
                session.restore(false);
            }
            checkpoint("identity-data-user-started");
            try {
                identityRecheckConsent(session, required);
            } catch (const EngineConsentLost&) {
                if (session.isLoaded())
                    session.pause();
                transaction.rollback();
                NSDictionary* rollback =
                    identityAccountCommand(session, snapshot, @"rollback", true);
                if (![rollback[@"ok"] isEqual:@YES])
                    return rollback;
                fs::remove(context);
                NSMutableDictionary* pending =
                    [identityPending(@"consent-reprompt-expected") mutableCopy];
                pending[@"detail"] = @"LoopZ Engine did not report the required access. This "
                                     @"account's update was undone.";
                return pending;
            }
            checkpoint("identity-data-consent-verified");
            transaction.commit();
            record[@"committed"] = @YES;
            saveIdentityRecord(directory, record);
        }
    } else {
        if (NSDictionary* pending = restoreConsentContext())
            return pending;
        NSDictionary* prepared = identityAccountCommand(session, snapshot, @"prepare", true);
        if (![prepared[@"ok"] isEqual:@YES])
            return prepared;
        checkpoint("identity-data-defaults-prepared");
    }
    // Committed file recovery may follow reboot; restore this account's own
    // session before declaring its defaults/receipt finished.
    if ([record[@"job"] isEqual:@YES]) {
        selectTarget();
        session.savedRoutes = audioTreeDigest(accountDirectory / "routes.json");
        session.restore(false);
    }
    checkpoint("identity-data-committed-session-started");
    try {
        identityRecheckConsent(session, required);
    } catch (const EngineConsentLost&) {
        return identityPending(@"consent-reprompt-expected", false);
    }
    checkpoint("identity-data-committed-consent-verified");
    NSDictionary* result = identityAccountCommand(session, snapshot, @"commit", true);
    if (![result[@"ok"] isEqual:@YES])
        return result;
    checkpoint("identity-data-defaults-committed");
    NSMutableDictionary* choices =
        [session.identityRequest mutableCopy] ?: [NSMutableDictionary dictionary];
    choices[@"consentWaived"] = identityEffectiveWaivers(session, required);
    writeIdentityAccountReceipt(session.home, session.uid, choices);
    checkpoint("identity-data-receipt");
    fs::remove(context);
    checkpoint("identity-data-finished");
    return @{
        @"ok" : @YES,
        @"accountDataMigrated" : @YES,
        @"loginChoice" : session.identityRequest[@"loginChoice"] ?: @"off",
        @"consentWaived" : identityEffectiveWaivers(session, required)
    };
}

void identityTargetOnlyRepair(Session& session, const fs::path& snapshot,
                              NSDictionary * __strong & deferral) {
    // Per-account job/data publication belongs to account finish. Use an empty
    // private account for root repair so a dormant legacy job is neither started
    // nor rewritten, and no saved mix is read or changed by ordinary Repair.
    session = Session(session.uid, snapshot / "identity-root-repair-account");
    NSMutableDictionary* pending =
        [identityAccountPending(session, @"account-finish-required", false) mutableCopy];
    pending[@"identityTargetRepairOnly"] = @YES;
    pending[@"otherAccountsLegacyActive"] = @[];
    deferral = pending;
}
bool identityInstalledLegacySet(const fs::path& oldDaemon, const fs::path& bridgeDaemon) {
    if ((!fs::exists(oldDaemon) && !fs::exists(bridgeDaemon)) ||
        (fs::exists(daemon) && ![plist(daemon) isEqual:identityDaemon(false)]))
        return false;
    require(!fs::exists(oldDaemon) || legacyIdentityDaemon(plist(oldDaemon), false),
            "The legacy routing job was modified.");
    require(!fs::exists(bridgeDaemon) || legacyIdentityDaemon(plist(bridgeDaemon), true),
            "The legacy bridge job was modified.");
    try {
        verify(driver, @LOOPZ_ID_LEGACY_DRIVER, false, true);
        if (fs::exists(oldDaemon))
            verify(support / "loopz-routing-broker", @LOOPZ_ID_LEGACY_ROUTING_BROKER, false, true);
        if (fs::exists(bridgeDaemon))
            verify(support / "loopz-broker", @LOOPZ_ID_LEGACY_BROKER, false, true);
        const auto original =
            fs::exists(legacy / "Contents/MacOS/LoopZ Engine") ? legacy : preferred;
        if (fs::exists(original / "Contents/MacOS/LoopZ Engine"))
            verify(original, @LOOPZ_ID_LEGACY_ENGINE, false, true);
    } catch (const std::exception&) {
        // Target repair also repairs damaged components. Failed legacy identity
        // recognition is not evidence that historical proof is current.
        return false;
    }
    return true;
}
NSDictionary* maintainIdentityComponents(Session& session, int jobDirectory,
                                         const fs::path& payload, const fs::path& snapshot,
                                         bool allowActivation, gid_t userGroup,
                                         const std::function<void()>& sameUser,
                                         NSDictionary * __strong & deferral,
                                         NSDictionary* request = nil) {
    const auto directory = support / "identity-migration";
    const auto context = directory / "context.plist";
    const auto oldDaemon = daemon.parent_path() / LOOPZ_ID_LEGACY_ROUTING_PLIST;
    const auto bridgeDaemon = daemon.parent_path() / LOOPZ_ID_LEGACY_BRIDGE_PLIST;
    const auto oldLabel = std::string("system/") + LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL;
    const auto targetLabel = std::string("system/") + LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON;
    const auto bridgeLabel = std::string("system/") + LOOPZ_ID_LEGACY_BRIDGE;
    const auto routes = session.home / "Library/Application Support/LoopZ/routes.json";
    const auto backup = session.home / "Library/Application Support/LoopZ/routes.json.backup";
    const auto reloadMarker = support / "identity-rollback-reload.plist";
    const auto machineReceipt = support / "identity-machine-receipt.plist";
    if ([request[@"action"] isEqual:@"identity-account-finish"] && !fs::exists(context))
        return preparePassiveIdentityAccount(session, snapshot, userGroup);
    const bool legacyReinstall = !fs::exists(context) &&
                                 (fs::exists(machineReceipt) || fs::exists(daemon)) &&
                                 identityInstalledLegacySet(oldDaemon, bridgeDaemon);
    if (fs::exists(machineReceipt) && legacyReinstall) {
        validateInstalledEntry(machineReceipt, false, 0);
        require(identityMachineRecordShapeValid(plist(machineReceipt)),
                "Invalid machine identity receipt.");
        // A verified legacy reinstall supersedes historical target proof. No
        // user data/receipts are deleted; the normal migration journal runs anew.
        fs::remove(machineReceipt);
        const int fd = open(support.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        const bool durable = fd >= 0 && !fsync(fd);
        if (fd >= 0)
            close(fd);
        require(durable, "The stale machine receipt could not be retired.");
    }
    if (fs::exists(support / "identity-machine-receipt.plist") &&
        (!fs::exists(context) || !fs::exists(identityAccountFinalization(session.home)))) {
        const auto ordinaryJournal = support / "maintenance.plist";
        const auto ordinaryContext = support / "maintenance-session.plist";
        if (fs::exists(ordinaryJournal) && fs::exists(ordinaryContext)) {
            validateInstalledEntry(support / "identity-machine-receipt.plist", false, 0);
            require(
                identityMachineRecordShapeValid(plist(support / "identity-machine-receipt.plist")),
                "Invalid machine identity receipt.");
            validateInstalledEntry(ordinaryContext, false, 0);
            if ([plist(ordinaryContext, 32 * 1024 * 1024)[@"transactionKind"]
                    isEqual:@"audio-repair"]) {
                if ([plist(ordinaryContext, 32 * 1024 * 1024)[@"identityTargetRepairOnly"]
                        isEqual:@YES])
                    identityTargetOnlyRepair(session, snapshot, deferral);
                return nil; // Its fixed target-only journal verifies and renews the receipt.
            }
        }
        const bool verifiedMachine = identityMachineMigrated();
        if (!verifiedMachine) {
            // The root receipt records a historical machine commit. A damaged
            // target component must remain repairable; only live status proof
            // stays false until the target-only repair has verified its commit.
            validateInstalledEntry(support / "identity-machine-receipt.plist", false, 0);
            require(
                identityMachineRecordShapeValid(plist(support / "identity-machine-receipt.plist")),
                "Invalid machine identity receipt.");
            if (fs::exists(session.job) &&
                [plist(session.job)[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL])
                identityTargetOnlyRepair(session, snapshot, deferral);
            return nil;
        }
        require(verifiedMachine,
                "The machine identity receipt no longer matches the installed components.");
        // A verified machine commit releases every account even if the initiating
        // account's defaults or Login Items cannot finish. Root touches only its journal.
        if (fs::exists(context)) {
            validateInstalledEntry(context, false, 0);
            NSDictionary* committed = plist(context, 32 * 1024 * 1024);
            require([committed[@"commitObserved"] isEqual:@YES],
                    "Unverified identity context after machine commit.");
            fs::remove(context);
        }
        const auto journal = directory / "maintenance.plist";
        if (fs::exists(journal)) {
            validateInstalledEntry(journal, false, 0);
            NSDictionary* committed = plist(journal);
            require([committed[@"phase"] isEqual:@"committed"],
                    "Uncommitted identity journal after machine receipt.");
            NSString* leaf = committed[@"workspace"];
            require([leaf isKindOfClass:NSString.class] && [leaf hasPrefix:@".maintenance-"] &&
                        [[NSUUID alloc] initWithUUIDString:[leaf substringFromIndex:13]],
                    "Invalid committed identity workspace.");
            requireIdentityDirectory(directory / leaf.UTF8String);
            fs::remove(journal);
            fs::remove_all(directory / leaf.UTF8String);
        }
        cleanIdentityOrphans(directory);
        fs::remove(support / "activation-required.plist");
        if (fs::exists(identityAccountFinalization(session.home)))
            return finishIdentityAccountCommit(session, snapshot, userGroup);
        // Dormant legacy jobs are inert. WP4b finishes this account, without
        // validating its retired legacy Engine or entering shared migration again.
        if ((fs::exists(session.job) &&
             [plist(session.job)[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL]) ||
            (identityHasLegacyAccountData(session.home) &&
             !identityAccountDataCommitted(session.home, session.uid))) {
            NSMutableDictionary* pending =
                [identityAccountPending(session, @"account-finish-required") mutableCopy];
            pending[@"identityMachineMigrated"] = @YES;
            pending[@"targetIdentityVerified"] = @YES;
            pending[@"detail"] =
                @"Finish the update for this account; other accounts keep their own settings.";
            return pending;
        }
        return nil;
    }
    if (!fs::exists(context) && fs::exists(reloadMarker)) {
        validateInstalledEntry(reloadMarker, false, session.uid);
        NSDictionary* pending = plist(reloadMarker, 32 * 1024 * 1024);
        require([pending[@"uid"] isEqual:@(session.uid)],
                "Sign in to the account that needs the legacy audio reload.");
        const auto reloadBroker =
            support /
            ([pending[@"bridgeBroker"] isEqual:@YES] ? "loopz-broker" : "loopz-routing-broker");
        if (![pending[@"driver"] isEqual:@(audioTreeDigest(driver).c_str())] ||
            ![pending[@"broker"] isEqual:@(audioTreeDigest(reloadBroker).c_str())]) {
            NSMutableDictionary* changed =
                [identityPending(@"legacy-reload-state-changed") mutableCopy];
            changed[@"audioReloadRequired"] = @YES;
            changed[@"audioDefaultsPreserved"] = @NO;
            changed[@"activationRequired"] = @YES;
            changed[@"recoveryAction"] = @"finish-verified-legacy-reload";
            changed[@"detail"] =
                @"The saved legacy reload no longer matches the installed audio "
                @"components. Recover matching legacy components before finishing setup.";
            if (!allowActivation)
                return changed;
            try {
                verify(driver, @LOOPZ_ID_LEGACY_DRIVER, false, true);
                verify(reloadBroker,
                       [pending[@"bridgeBroker"] isEqual:@YES] ? @LOOPZ_ID_LEGACY_BROKER
                                                               : @LOOPZ_ID_LEGACY_ROUTING_BROKER,
                       false, true);
                require([pending[@"bridgeBroker"] isEqual:@YES]
                            ? legacyIdentityDaemon(plist(bridgeDaemon), true)
                            : legacyIdentityDaemon(plist(oldDaemon), false),
                        "The restored legacy broker definition is not recognized.");
            } catch (const std::exception&) {
                return changed; // Never reload changed bytes without exact legacy trust.
            }
            NSMutableDictionary* verified = [pending mutableCopy];
            verified[@"driver"] = @(audioTreeDigest(driver).c_str());
            verified[@"broker"] = @(audioTreeDigest(reloadBroker).c_str());
            writeIdentityStage(reloadMarker, verified);
            syncAudioTree(reloadMarker);
            pending = verified;
        }
        if (!allowActivation) {
            NSMutableDictionary* result = [identityPending(@"activation-required") mutableCopy];
            result[@"activationRequired"] = @YES;
            result[@"audioReloadRequired"] = @YES;
            result[@"audioDefaultsPreserved"] = @NO;
            return result;
        }
        NSData* bytes = pending[@"catalog"];
        require([bytes isKindOfClass:NSData.class], "Invalid audio reload snapshot.");
        NSDictionary* before =
            dictionary(std::string(static_cast<const char*>(bytes.bytes), bytes.length));
        AudioCatalog restored(payload);
        NSMutableSet* saved = [NSMutableSet set];
        for (NSString* key in @[ @"defaultInput", @"defaultOutput", @"defaultSystemOutput" ]) {
            require([before[key] isKindOfClass:NSString.class] && [before[key] length],
                    "Invalid saved audio selection.");
            if (loopz_identity::isLoopZDeviceUid(before[key]))
                [saved addObject:loopz_identity::canonicalDeviceUid(before[key])];
        }
        requireIdle(restored.read(), saved);
        sameUser();
        verify(driver, @LOOPZ_ID_LEGACY_DRIVER, false, true);
        verify(reloadBroker,
               [pending[@"bridgeBroker"] isEqual:@YES] ? @LOOPZ_ID_LEGACY_BROKER
                                                       : @LOOPZ_ID_LEGACY_ROUTING_BROKER,
               false, true);
        activateAudioService(coreAudio());
        restoreAudioDefaults(before, restored);
        fs::remove(reloadMarker);
        fs::remove(support / "activation-required.plist");
        return @{@"ok" : @YES, @"legacyReloadCompleted" : @YES, @"identityMigrated" : @NO};
    }
    if (!fs::exists(context)) {
        session.inspect();
        const bool legacyInstalled =
            fs::exists(oldDaemon) || fs::exists(bridgeDaemon) ||
            [session.expectedJob[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL];
        // Ordinary target repair must not depend on another account's data.
        if (!legacyInstalled)
            return nil;
        if (fs::exists(support / "maintenance.plist")) {
            NSDictionary* pending =
                fs::exists(support / "maintenance-session.plist")
                    ? plist(support / "maintenance-session.plist", 32 * 1024 * 1024)
                    : nil;
            const bool location =
                [pending[@"transactionKind"] isEqual:@"engine-location"] ||
                [pending[@"version"] isEqual:@1] || [pending[@"legacyTarget"] isEqual:@YES] ||
                [pending[@"job"][@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL];
            if (legacyInstalled && (location || !pending)) {
                NSMutableDictionary* result =
                    [identityPending(@"engine-location-recovery-required") mutableCopy];
                result[@"recoveryAction"] = @"run-compatible-legacy-repair";
                result[@"detail"] = @"Recover the interrupted legacy Engine-location update with "
                                    @"matching legacy components first.";
                deferral = result;
            }
            return nil; // Ordinary repair owns its own journal and fixed plan.
        }
    }
    cleanIdentityOrphans(directory);
    if (fs::exists(context) && !fs::exists(directory / "maintenance.plist")) {
        validateInstalledEntry(context, false, session.uid);
        NSDictionary* previous = plist(context, 32 * 1024 * 1024);
        if ([@[ @"identity-snapshot", @"identity-account-preparing", @"identity-account-prepared" ]
                containsObject:previous[@"phase"]]) {
            require([previous[@"uid"] isEqual:@(session.uid)],
                    "Sign in to the account preparing identity migration.");
            // No files/jobs changed: keep approval and snapshot live intent.
            fs::remove(context);
        }
    }
    if (!fs::exists(context)) {
        session.inspect();
        NSMutableArray* warnings = [NSMutableArray array];
        NSMutableArray* dormant = [NSMutableArray array];
        NSMutableArray* active = [NSMutableArray array];
        bool otherLegacy = false;
        try {
            otherLegacy =
                otherAccountLegacyActive(session.uid, session.home, warnings, dormant, active);
        } catch (...) {
            return identityPending(@"identity-account-scan-unavailable");
        }
        NSMutableDictionary* inventory = [NSMutableDictionary dictionary];
        if (warnings.count)
            inventory[@"identityAccountScanWarnings"] = warnings;
        if (dormant.count)
            inventory[@"otherAccountsLegacyDormant"] = dormant;
        if (otherLegacy) {
            [inventory addEntriesFromDictionary:identityPending(@"other-account-active")];
            inventory[@"otherAccountsLegacyActive"] = active;
            inventory[@"detail"] =
                [NSString stringWithFormat:@"Sign out of %@ or quit LoopZ there, then try again.",
                                           [active componentsJoinedByString:@", "]];
            return inventory;
        }
        if (inventory.count)
            deferral = inventory;
        if (!fs::exists(oldDaemon) && !fs::exists(bridgeDaemon) &&
            ![session.expectedJob[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL])
            return nil;
    }
    struct RouteDirectory {
        int fd;
        ~RouteDirectory() {
            if (fd >= 0)
                close(fd);
        }
    } routeDirectory{fs::exists(routes.parent_path())
                         ? identityAccountDirectory(routes.parent_path(), session.uid)
                         : -1};
    if (!fs::exists(directory)) {
        require(fs::create_directory(directory), "Identity recovery directory is unavailable.");
        require(!chmod(directory.c_str(), 0700), "Identity recovery directory is unsafe.");
    }
    struct stat directoryInfo{};
    require(!lstat(directory.c_str(), &directoryInfo) && S_ISDIR(directoryInfo.st_mode) &&
                directoryInfo.st_uid == installOwner() && (directoryInfo.st_mode & 0777) == 0700,
            "Identity recovery directory is unsafe.");
    if (fs::exists(context))
        validateInstalledEntry(context, false, session.uid);
    NSMutableDictionary* record = nil;
    NSDictionary* oldJob = nil;
    NSDictionary* oldBroker = nil;
    NSDictionary* oldBridge = nil;
    bool recovering = fs::exists(context);
    AudioCatalog catalog(payload);
    const auto core = coreAudio();
    auto expectedCore = core;
    NSDictionary* originalCatalog = catalog.read();
    if (recovering) {
        record = [plist(context, 32 * 1024 * 1024) mutableCopy];
        require([record[@"version"] isEqual:@1] && [record[@"uid"] isEqual:@(session.uid)] &&
                    [record[@"loaded"] isKindOfClass:NSNumber.class] &&
                    [record[@"hasRoutes"] isKindOfClass:NSNumber.class] &&
                    [record[@"hasBackup"] isKindOfClass:NSNumber.class] &&
                    [record[@"catalog"] isKindOfClass:NSData.class],
                "Sign in to the account that started identity migration to recover it.");
        originalCatalog = dictionary(std::string(
            static_cast<const char*>([record[@"catalog"] bytes]), [record[@"catalog"] length]));
        oldJob = record[@"job"];
        oldBroker = record[@"broker"];
        oldBridge = record[@"bridge"];
        session.loaded = [record[@"loaded"] boolValue];
        session.expected =
            record[@"state"]
                ? dictionary(std::string(static_cast<const char*>([record[@"state"] bytes]),
                                         [record[@"state"] length]))
                : nil;
    } else {
        // A fresh install or an already migrated account is ordinary P2
        // maintenance. Presence of another account alone never triggers migration.
        if (!fs::exists(oldDaemon) && !fs::exists(bridgeDaemon) &&
            ![session.expectedJob[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL])
            return nil;
        if (otherAccountLegacyActive(session.uid, session.home)) {
            return identityAccountPending(session, @"other-account-active");
        }
        oldJob = session.expectedJob;
        if (!session.expected && fs::exists(routes)) {
            NSData* bytes = boundedData(routes, kMaximumRouteFileBytes);
            decodeRouteDocumentJSON(
                std::string(static_cast<const char*>(bytes.bytes), bytes.length));
            NSDictionary* document =
                [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
            session.expected = @{@"document" : document, @"runtime" : @{}};
        }
        oldBroker = fs::exists(oldDaemon) ? plist(oldDaemon) : nil;
        oldBridge = fs::exists(bridgeDaemon) ? plist(bridgeDaemon) : nil;
        NSMutableSet* saved = [NSMutableSet set];
        for (NSDictionary* device in session.expected[@"document"][@"devices"])
            [saved addObject:[@LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX
                                 stringByAppendingString:device[@"id"]]];
        requireIdle(originalCatalog, saved);
        NSData* catalogBytes =
            [NSJSONSerialization dataWithJSONObject:originalCatalog options:0 error:nil];
        record = [@{
            @"version" : @1,
            @"uid" : @(session.uid),
            @"loaded" : @(session.loaded),
            @"hasRoutes" : @(fs::exists(routes)),
            @"hasBackup" : @(fs::exists(backup)),
            @"catalog" : catalogBytes,
            @"phase" : @"snapshot",
            @"legacyReinstall" : @(legacyReinstall)
        } mutableCopy];
        if (oldJob)
            record[@"job"] = oldJob;
        if (oldBroker)
            record[@"broker"] = oldBroker;
        if (oldBridge)
            record[@"bridge"] = oldBridge;
        if (session.expected)
            record[@"state"] =
                [NSJSONSerialization dataWithJSONObject:session.expected options:0 error:nil];
    }
    require(!oldBroker || legacyIdentityDaemon(oldBroker, false),
            "The legacy routing job was modified.");
    require(!oldBridge || legacyIdentityDaemon(oldBridge, true),
            "The legacy bridge job was modified.");
    if (!recovering) {
        if (oldJob) {
            const auto original = fs::path([oldJob[@"ProgramArguments"][0] UTF8String])
                                      .parent_path()
                                      .parent_path()
                                      .parent_path();
            const auto executable = original / "Contents/MacOS/LoopZ Engine";
            if (!fs::exists(original) || !fs::exists(executable))
                record[@"forwardOnly"] = @YES;
            else
                verify(original, @LOOPZ_ID_LEGACY_ENGINE, false, true);
        }
        if (fs::exists(driver))
            verify(driver, @LOOPZ_ID_LEGACY_DRIVER);
        if (fs::exists(legacy / "Contents/MacOS/LoopZ Engine"))
            verify(legacy, @LOOPZ_ID_LEGACY_ENGINE, false, true);
        if (oldBroker)
            verify(support / "loopz-routing-broker", @LOOPZ_ID_LEGACY_ROUTING_BROKER);
        if (fs::exists(support / "loopz-broker"))
            verify(support / "loopz-broker", @LOOPZ_ID_LEGACY_BROKER);
    }
    session.expectedJob = oldJob;
    NSDictionary* targetJob = nil;
    if (oldJob) {
        NSMutableDictionary* migrated = [session.migratedJob() mutableCopy];
        migrated[@"Label"] = @LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION;
        migrated[@"MachServices"] = @{@LOOPZ_ID_TARGET_MACH_SERVICES_EDITOR_CONTROL : @YES};
        targetJob = migrated;
        writeIdentityStage(snapshot / "identity-job.plist", targetJob);
        require(jobDirectory >= 0, "The account background directory is unavailable.");
    }
    auto plan = entries(payload);
    // Helper admission has already completed. Order within the one rollback
    // journal: broker/pins, Engine, driver, then per-user graph and job.
    auto driverEntry = plan[5], engineEntry = plan[6];
    plan.resize(5);
    plan.push_back(engineEntry);
    plan.push_back(driverEntry);
    for (const auto& [path, present] :
         std::array<std::pair<fs::path, bool>, 2>{{{routes, [record[@"hasRoutes"] boolValue]},
                                                   {backup, [record[@"hasBackup"] boolValue]}}}) {
        if (!present)
            continue;
        const auto source =
            snapshot / (path == routes ? "identity-routes.json" : "identity-backup.json");
        if (!recovering) {
            NSData* bytes = boundedData(path, kMaximumRouteFileBytes);
            decodeRouteDocumentJSON(
                std::string(static_cast<const char*>(bytes.bytes), bytes.length));
            NSDictionary* document =
                [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
            writeIdentityStage(source, identityMappedSettings(document), true);
        }
        // Pin the graph's parent separately below; the job descriptor pins Session/.
        require(routeDirectory.fd >= 0, "The account graph directory is unavailable.");
        plan.push_back({source, path, routeDirectory.fd, true});
    }
    if (oldJob)
        plan.push_back({snapshot / "identity-job.plist", session.job, jobDirectory, true});
    plan.push_back({{}, oldDaemon});
    plan.push_back({{}, bridgeDaemon});
    plan.push_back({{}, support / "loopz-broker"});
    plan.push_back({{}, legacy});
    for (const auto& entry : plan)
        validateInstalledEntry(entry.target,
                               entry.target == session.job || entry.target == routes ||
                                   entry.target == backup || entry.target == legacy,
                               session.uid);
    if (!recovering) {
        if (!fixture && !session.identityRequest[@"loginChoice"])
            return @{
                @"ok" : @NO,
                @"code" : @"invalid-maintenance-request",
                @"field" : @"loginChoice",
                @"detail" :
                    @"Choose whether LoopZ should start at login before updating its identity."
            };
        verify(payload / "LoopZ Engine.app", @LOOPZ_ID_TARGET_BUNDLES_ENGINE, false, true);
        if (NSDictionary* consent =
                identityConsentPreflight(session, identityRequiredConsent(session))) {
            NSMutableDictionary* pending = [consent mutableCopy];
            pending[@"forwardOnly"] = record[@"forwardOnly"] ?: @NO;
            return pending;
        }
        if (!allowActivation) {
            // No files changed: v0.2.3 must not inherit a spurious reload marker.
            NSMutableDictionary* pending = [identityPending(@"activation-required") mutableCopy];
            pending[@"activationRequired"] = @YES;
            pending[@"forwardOnly"] = record[@"forwardOnly"] ?: @NO;
            return pending;
        }
    }
    if (recovering && record[@"request"])
        session.identityRequest = record[@"request"];
    else if (session.identityRequest)
        record[@"request"] = session.identityRequest;
    session.identityConsentRequired = identityRequiredConsent(session);
    NSArray* requiredConsent = session.identityConsentRequired;
    const auto step = [&](const char* phase) {
        record[@"phase"] = @(phase);
        saveIdentityRecord(directory, record);
        checkpoint(phase);
    };
    const auto account = [&](NSString* action) {
        return identityAccountCommand(session, snapshot, action);
    };
    const auto stopSessions = [&] {
        if (!oldJob)
            return;
        stopIdentityJob(session.domain + "/" + LOOPZ_ID_LEGACY_SESSION_JOB_LABEL, session.job,
                        oldJob);
        stopIdentityJob(session.domain + "/" + LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION,
                        session.job, targetJob);
        session.paused = session.loaded;
    };
    const auto stopBrokers = [&] {
        stopIdentityJob(targetLabel, daemon, identityDaemon(false));
        stopIdentityJob(oldLabel, oldDaemon, oldBroker);
        stopIdentityJob(bridgeLabel, bridgeDaemon, oldBridge);
    };
    const auto restoreOldJobs = [&] {
        require(!oldBroker || [plist(oldDaemon) isEqual:oldBroker],
                "The legacy routing definition changed during recovery.");
        require(!oldBridge || [plist(bridgeDaemon) isEqual:oldBridge],
                "The legacy bridge definition changed during recovery.");
        require(!oldJob || [plist(session.job) isEqual:oldJob],
                "The legacy session definition changed during recovery.");
        if ([record[@"brokerLoaded"] isEqual:@YES] &&
            !identityLoaded(oldLabel, oldDaemon, oldBroker))
            command({"/bin/launchctl", "bootstrap", "system", oldDaemon.string()});
        if ([record[@"bridgeLoaded"] isEqual:@YES] &&
            !identityLoaded(bridgeLabel, bridgeDaemon, oldBridge))
            command({"/bin/launchctl", "bootstrap", "system", bridgeDaemon.string()});
        if (oldJob && [record[@"loaded"] isEqual:@YES] && ![record[@"forwardOnly"] isEqual:@YES]) {
            // A missing original Engine was already broken. Restore its files,
            // but do not make rollback depend on starting an absent executable.
            session.selectJob(oldJob);
            session.savedRoutes = audioTreeDigest(routes);
            session.restore(false);
        }
        if ([record[@"targetBrokerLoaded"] isEqual:@YES]) {
            require([plist(daemon) isEqual:identityDaemon(false)],
                    "The stale target definition changed during rollback.");
            if (!identityLoaded(targetLabel, daemon, identityDaemon(false)))
                command({"/bin/launchctl", "bootstrap", "system", daemon.string()});
        }
        sameUser();
        if (([record[@"activationOccurred"] isEqual:@YES] ||
             [record[@"driverPromoted"] isEqual:@YES])) {
            writeIdentityStage(
                reloadMarker, @{
                    @"uid" : @(session.uid),
                    @"catalog" : record[@"catalog"],
                    @"driver" : @(audioTreeDigest(driver).c_str()),
                    @"bridgeBroker" : @(!oldBroker && oldBridge != nil),
                    @"broker" : @(audioTreeDigest(support / (!oldBroker && oldBridge
                                                                 ? "loopz-broker"
                                                                 : "loopz-routing-broker"))
                                      .c_str())
                });
            syncAudioTree(reloadMarker);
            recordPendingActivation(session.uid);
            restoreAudioDefaults(originalCatalog, catalog, true);
        } else
            restoreAudioDefaults(originalCatalog, catalog);
    };
    const auto immutableCommittedEntry = [&](size_t index) {
        return plan[index].target != routes && plan[index].target != backup &&
               plan[index].target != session.job && plan[index].target != legacy;
    };
    bool committedFiles = false;
    const auto observeCommit = [&] {
        committedFiles = true;
        // Commit proof comes from the journal's prepared hashes, never a new
        // digest of whatever happens to be on disk during recovery.
        const auto journal = directory / "maintenance.plist";
        NSArray* digests =
            fs::exists(journal) ? plist(journal)[@"new"] : record[@"committedDigests"];
        require([digests isKindOfClass:NSArray.class] && digests.count == plan.size(),
                "Invalid committed identity digests.");
        record[@"commitObserved"] = @YES;
        record[@"committedDigests"] = digests;
        step("identity-file-commit-observed");
        recordIdentityAccountFinalization(session, targetJob, [record[@"loaded"] isEqual:@YES]);
        checkpoint("identity-machine-receipt-writing");
        writeIdentityMachineReceipt(plan, digests);
        checkpoint("identity-machine-receipt");
    };
    AudioInstallTransaction transaction(directory, plan, [&](const char* phase, size_t index) {
        if (std::string_view(phase) == "changing" && index == 6) {
            record[@"driverPromoted"] = @YES;
            saveIdentityRecord(directory, record); // Before driver rename; reboot can load it.
        }
        if (std::string_view(phase) == "committed") {
            checkpoint("identity-file-committed-before-observed");
            observeCommit();
        }
        checkpoint(("identity-file-" + std::string(phase) + "-" + std::to_string(index)).c_str());
    });
    const auto withPreservedEdits = [&](NSDictionary* result) -> NSDictionary* {
        if (transaction.preservedEdits().empty())
            return result;
        NSMutableDictionary* output = [result mutableCopy];
        NSMutableArray* paths = [NSMutableArray array];
        for (const auto& path : transaction.preservedEdits())
            [paths addObject:text(path)];
        output[@"preservedUserEdits"] = paths;
        return output;
    };
    if (recovering) {
        // The metadata commit decision is durable before file commit. Recovery
        // finishes account retirement only for a fully committed file journal.
        const auto journal = directory / "maintenance.plist";
        const bool committed =
            (fs::exists(journal) && [plist(journal)[@"phase"] isEqual:@"committed"]) ||
            [record[@"commitObserved"] isEqual:@YES];
        if (committed) {
            // If the first receipt write failed, retain observed journal proof
            // before recover() cleans it. Journal absence is never commit proof.
            if ([record[@"commitObserved"] isEqual:@YES]) {
                NSArray* digests = record[@"committedDigests"];
                require([digests isKindOfClass:NSArray.class] && digests.count == plan.size(),
                        "Invalid committed identity receipt.");
                for (size_t i = 0; i < plan.size(); ++i)
                    if (immutableCommittedEntry(i))
                        require([digests[i] isEqual:@(audioTreeDigest(plan[i].target).c_str())],
                                "The committed identity tree changed.");
            }
            if (fs::exists(journal))
                transaction.recover(immutableCommittedEntry, observeCommit);
            else
                observeCommit();
            require([plist(daemon) isEqual:identityDaemon(false)],
                    "The committed broker definition changed.");
            if (!identityLoaded(targetLabel, daemon, identityDaemon(false)))
                command({"/bin/launchctl", "bootstrap", "system", daemon.string()});
            require(identityLoaded(targetLabel, daemon, identityDaemon(false)),
                    "The committed target broker did not load.");
            if (oldJob && [record[@"loaded"] isEqual:@YES]) {
                if (!fs::exists(session.job)) {
                    require(jobDirectory >= 0, "The account background directory is unavailable.");
                    const auto source = snapshot / "recovered-identity-job.plist";
                    writeIdentityStage(source, targetJob);
                    require(!chown(source.c_str(), session.uid, userGroup),
                            "The target session owner could not be restored.");
                    syncAudioTree(source); // Ownership is durable before publication.
                    require(!renameat(AT_FDCWD, source.c_str(), jobDirectory,
                                      session.job.filename().c_str()) &&
                                !fsync(jobDirectory),
                            "The target session definition could not be restored.");
                }
                require([plist(session.job) isEqual:targetJob],
                        "The committed session definition changed.");
                if (!identityLoaded(session.domain + "/" +
                                        LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION,
                                    session.job, targetJob))
                    session.userCommand(
                        {"/bin/launchctl", "bootstrap", session.domain, session.job.string()});
                require(identityLoaded(session.domain + "/" +
                                           LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION,
                                       session.job, targetJob),
                        "The committed target session did not load.");
            }
            fs::remove(context);
            checkpoint("identity-machine-committed");
            NSDictionary* result = finishIdentityAccountCommit(session, snapshot, userGroup);
            if (![result[@"ok"] isEqual:@YES])
                return result;
            fs::remove(support / "activation-required.plist");
            return @{
                @"ok" : @YES,
                @"identityMigrated" : @YES,
                @"targetIdentityVerified" : @YES,
                @"consentRepromptExpected" : @YES,
                @"identityMachineMigrated" : @YES,
                @"forwardOnly" : record[@"forwardOnly"] ?: @NO,
                @"recoveredInterruptedUpdate" : @YES
            };
        }
        if (([record[@"phase"] isEqual:@"identity-account-prepared"] ||
             [record[@"phase"] isEqual:@"identity-prepared"]) &&
            fs::exists(journal) && [plist(journal)[@"phase"] isEqual:@"prepared"]) {
            // prepare() persisted staging, but no service or file was changed.
            transaction.recover();
            fs::remove(context);
            return maintainIdentityComponents(session, jobDirectory, payload, snapshot,
                                              allowActivation, userGroup, sameUser, deferral,
                                              request);
        }
        stopSessions();
        stopBrokers();
        step("identity-rolling-back");
        std::exception_ptr recoveryFailure;
        try {
            transaction.recover();
        } catch (...) {
            recoveryFailure = std::current_exception();
        }
        if (([record[@"activationOccurred"] isEqual:@YES] ||
             [record[@"driverPromoted"] isEqual:@YES]))
            recordPendingActivation(session.uid);
        restoreOldJobs();
        if (recoveryFailure)
            std::rethrow_exception(recoveryFailure);
        checkpoint("identity-legacy-restored");
        NSDictionary* accountResult = nil;
        try {
            accountResult = account(@"rollback");
        } catch (const std::exception&) {
            accountResult = identityPending(@"account-rollback-pending");
        }
        fs::remove(context);
        if (![accountResult[@"ok"] isEqual:@YES])
            return withPreservedEdits(accountResult);
        if (([record[@"activationOccurred"] isEqual:@YES] ||
             [record[@"driverPromoted"] isEqual:@YES])) {
            NSMutableDictionary* pending = [identityPending(@"activation-required") mutableCopy];
            pending[@"activationRequired"] = @YES;
            pending[@"audioReloadRequired"] = @YES;
            pending[@"audioDefaultsPreserved"] = @NO;
            return withPreservedEdits(pending);
        }
        // A recovered attempt never silently retries a consent/activation change.
        return withPreservedEdits(identityPending(@"identity-recovered"));
    }
    record[@"brokerLoaded"] = @(identityLoaded(oldLabel, oldDaemon, oldBroker));
    record[@"bridgeLoaded"] = @(identityLoaded(bridgeLabel, bridgeDaemon, oldBridge));
    if ([record[@"legacyReinstall"] isEqual:@YES] && fs::exists(daemon)) {
        require([plist(daemon) isEqual:identityDaemon(false)],
                "The stale target definition changed.");
        record[@"targetBrokerLoaded"] =
            @(identityLoaded(targetLabel, daemon, identityDaemon(false)));
    } else
        require(!identityLoaded(targetLabel, daemon, nil), "A target identity is already in use.");
    if ([oldJob[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL])
        require(!identityLoaded(session.domain + "/" + LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION,
                                session.job, nil),
                "A target session is already in use.");
    step("identity-snapshot");
    bool prepared = false, servicesTouched = false;
    try {
        sameUser();
        step("identity-account-preparing");
        NSDictionary* approval = account(@"prepare");
        if (![approval[@"ok"] isEqual:@YES]) {
            // Preserve the pending target BTM registration so macOS can approve
            // it, with all legacy jobs/files still untouched.
            checkpoint("identity-account-pending");
            fs::remove(context);
            NSMutableDictionary* pending = [approval mutableCopy];
            pending[@"forwardOnly"] = record[@"forwardOnly"] ?: @NO;
            deferral = pending;
            return nil;
        }
        step("identity-account-prepared");
        transaction.prepare([&](const fs::path& staging) {
            verifyEngineStage(staging / "5");
            for (const auto& [index, identifier] : std::array<std::pair<size_t, NSString*>, 5>{
                     {{0, @LOOPZ_ID_TARGET_BUNDLES_ROUTING_BROKER},
                      {1, @LOOPZ_ID_TARGET_BUNDLES_CONFIG},
                      {2, @LOOPZ_ID_TARGET_ROUTING_INSTALL_CHECK},
                      {5, @LOOPZ_ID_TARGET_BUNDLES_ENGINE},
                      {6, @LOOPZ_ID_TARGET_BUNDLES_DRIVER_COMBINED}}})
                verify(staging / std::to_string(index), identifier, false, true);
            require([plist(staging / "4") isEqual:identityDaemon(false)],
                    "The target daemon definition is invalid.");
        });
        prepared = true;
        step("identity-prepared");
        servicesTouched = true;
        stopSessions();
        step("identity-user-stopped");
        stopBrokers();
        step("identity-brokers-stopped");
        sameUser();
        require(!otherAccountLegacyActive(session.uid, session.home),
                "Another account needs the legacy identity before activation.");
        transaction.promote();
        for (const auto& entry : plan) {
            if (entry.source.empty() || entry.targetDirectory < 0)
                continue;
            const int fd = openat(entry.targetDirectory, entry.target.filename().c_str(),
                                  O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
            struct stat info{};
            const bool owned = fd >= 0 && !fstat(fd, &info) && S_ISREG(info.st_mode) &&
                               info.st_nlink == 1 && !fchown(fd, session.uid, userGroup) &&
                               !fsync(fd);
            if (fd >= 0)
                close(fd);
            require(owned, "The account identity settings could not be published.");
        }
        step("identity-promoted");
        command({"/bin/launchctl", "bootstrap", "system", daemon.string()});
        require(identityLoaded(targetLabel, daemon, identityDaemon(false)),
                "The target broker did not load.");
        step("identity-broker-started");
        // Publish the broker first so the reloaded target plug-in can connect.
        // Mark possible activation durably BEFORE the OS operation; a timeout
        // or crash may already have reloaded the driver.
        record[@"activationOccurred"] = @YES;
        step("identity-activating");
        sameUser();
        expectedCore = activateAudioService(core);
        step("identity-activated");
        sameUser();
        if (oldJob) {
            session.selectJob(targetJob);
            session.savedRoutes = audioTreeDigest(routes);
            session.consent =
                [requiredConsent containsObject:@"microphone"] &&
                        ![identityEffectiveWaivers(session, requiredConsent)[@"microphone"]
                            isEqual:@YES]
                    ? @{@"microphone" : @"authorized"}
                    : nil;
            // Verify the restored graph; denied/not-determined application
            // capture is a bounded failure, with the legacy install restored.
            if (session.expected) {
                session.expected = identityMappedSettings(session.expected);
                if ([identityEffectiveWaivers(session, requiredConsent) count]) {
                    NSMutableDictionary* expected = [session.expected mutableCopy];
                    NSMutableDictionary* runtime =
                        [expected[@"runtime"] mutableCopy] ?: [NSMutableDictionary dictionary];
                    [runtime removeObjectForKey:@"restored"];
                    expected[@"runtime"] = runtime;
                    session.expected = expected;
                }
            }
            session.applicationCapture =
                applicationCaptureDocument(session.expected[@"document"]) &&
                ![identityEffectiveWaivers(session, requiredConsent)[@"application-capture"]
                    isEqual:@YES];
            if ([record[@"loaded"] isEqual:@YES] || requiredConsent.count)
                session.restore();
            session.inspect(); // Verify the loaded target job's full argv.
        }
        step("identity-user-started");
        temporaryGraph(session, payload, snapshot, true, catalog);
        temporaryGraph(session, payload, snapshot, false, catalog);
        if ([record[@"loaded"] isEqual:@YES])
            session.restore();
        restoreAudioDefaults(identityMappedSettings(originalCatalog), catalog);
        require(coreAudio() == expectedCore, "Core Audio changed during identity verification.");
        sameUser();
        require(!otherAccountLegacyActive(session.uid, session.home),
                "Another account needs the legacy identity.");
        identityRecheckConsent(session, requiredConsent);
        step("identity-consent-verified");
        step("identity-verified");
        transaction.retire();
        step("identity-retired");
        step("identity-committing");
        transaction.commit();
        prepared = false;
        committedFiles = true;
        fs::remove(context);
        checkpoint("identity-machine-committed");
        NSDictionary* result = finishIdentityAccountCommit(session, snapshot, userGroup);
        if (![result[@"ok"] isEqual:@YES])
            return result;
        fs::remove(support / "activation-required.plist");
        return @{
            @"ok" : @YES,
            @"identityMigrated" : @YES,
            @"targetIdentityVerified" : @YES,
            @"identityMigrationState" : @"consent-reprompt-expected",
            @"consentRepromptExpected" : @YES,
            @"identityMachineMigrated" : @YES,
            @"forwardOnly" : record[@"forwardOnly"] ?: @NO,
            @"savedGraphPreserved" : @YES,
            @"audioDefaultsPreserved" : @YES,
            @"consentWaived" : identityEffectiveWaivers(session, requiredConsent),
            @"loginChoice" : session.identityRequest[@"loginChoice"] ?: @"off"
        };
    } catch (const AudioMaintenanceInterruption&) {
        throw;
    } catch (...) {
        const auto error = std::current_exception();
        if (committedFiles)
            std::rethrow_exception(error);
        if (!servicesTouched) {
            if (prepared)
                transaction.rollback();
            fs::remove(context);
            // Retain additive defaults and approved Login Item for retry.
            std::rethrow_exception(error);
        }
        // Every side effect follows a durable context, including registration.
        // Leave it in place if rollback itself fails so next launch retries it.
        stopSessions();
        stopBrokers();
        record[@"commitObserved"] = @NO;
        step("identity-rolling-back");
        if (([record[@"activationOccurred"] isEqual:@YES] ||
             [record[@"driverPromoted"] isEqual:@YES]))
            recordPendingActivation(session.uid);
        std::exception_ptr rollbackFailure;
        if (prepared) {
            try {
                transaction.rollback();
            } catch (...) {
                rollbackFailure = std::current_exception();
            }
        }
        restoreOldJobs();
        if (rollbackFailure)
            std::rethrow_exception(rollbackFailure);
        checkpoint("identity-legacy-restored");
        NSDictionary* accountResult = nil;
        try {
            accountResult = account(@"rollback");
        } catch (const std::exception&) {
            accountResult = identityPending(@"account-rollback-pending");
        }
        fs::remove(context);
        if (![accountResult[@"ok"] isEqual:@YES]) {
            NSMutableDictionary* pending = [accountResult mutableCopy];
            pending[@"legacyServicesRestored"] = @YES;
            pending[@"activationRequired"] = @(([record[@"activationOccurred"] isEqual:@YES] ||
                                                [record[@"driverPromoted"] isEqual:@YES]));
            pending[@"audioReloadRequired"] = @(([record[@"activationOccurred"] isEqual:@YES] ||
                                                 [record[@"driverPromoted"] isEqual:@YES]));
            return withPreservedEdits(pending);
        }
        if (([record[@"activationOccurred"] isEqual:@YES] ||
             [record[@"driverPromoted"] isEqual:@YES])) {
            NSMutableDictionary* pending = [identityPending(@"activation-required") mutableCopy];
            pending[@"activationRequired"] = @YES;
            pending[@"audioReloadRequired"] = @YES;
            pending[@"audioDefaultsPreserved"] = @NO;
            pending[@"rollbackCompleted"] = @YES;
            pending[@"legacyServicesRestored"] = @YES;
            try {
                std::rethrow_exception(error);
            } catch (const EngineConsentLost&) {
                pending[@"code"] = @"consent-reprompt-expected";
                pending[@"identityMigrationState"] = @"consent-reprompt-expected";
                pending[@"detail"] =
                    @"LoopZ Engine did not report the required access, so the previous version was "
                    @"restored. Finish the pending audio reload before retrying.";
            } catch (...) {
            }
            return withPreservedEdits(pending);
        }
        try {
            std::rethrow_exception(error);
        } catch (const EngineConsentLost&) {
            return withPreservedEdits(identityPending(@"consent-reprompt-expected"));
        } catch (const std::runtime_error& failure) {
            if (std::string_view(failure.what()) ==
                "Another account needs the legacy identity before activation.")
                return withPreservedEdits(identityAccountPending(session, @"other-account-active"));
            if (std::string_view(failure.what()) == "identity-account-scan-unavailable")
                return withPreservedEdits(identityPending(@"identity-account-scan-unavailable"));
            if (std::string_view(failure.what()) == "identity-activation-required") {
                NSMutableDictionary* result = [identityPending(@"activation-required") mutableCopy];
                result[@"activationRequired"] = @YES;
                return result;
            }
            throw;
        }
    }
}
