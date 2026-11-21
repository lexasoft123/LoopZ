#include "../../native/platform/macos/desktop/identity_account.hpp"
#include "../../native/platform/macos/desktop/login.hpp"
#include <cassert>
#include <cstdio>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <unistd.h>
#include <sys/stat.h>
#include <thread>
#include <chrono>
using namespace loopz::macos;
namespace fs = std::filesystem;
namespace {
NSDictionary* helperReply(NSString* name) {
    static NSDictionary* replies = [] {
        NSData* bytes = [NSData dataWithContentsOfFile:@LOOPZ_IDENTITY_EDITOR_REPLIES];
        assert(bytes);
        NSDictionary* result = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
        assert([result isKindOfClass:NSDictionary.class]);
        return result;
    }();
    assert([replies[name] isKindOfClass:NSDictionary.class]);
    return replies[name];
}
NSDictionary* proof(bool migrated = true) {
    return helperReply(migrated ? @"identity-status" : @"identity-status-legacy");
}
struct Crash {}; // Not a normal adapter failure: simulate process death.
struct Fixture {
    fs::path root = fs::temp_directory_path() /
                    ("loopz-editor-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
    int target{0}, legacy{1}, afterRegister{1};
    int registrations{0}, legacyRemovals{0}, targetRemovals{0}, appRegistrations{0},
        helperRemovals{0}, requests{0}, prompts{0};
    bool available{true}, helperApproved{true}, verified{true}, helperRetireFails{false},
        legacyRetireFails{false}, saveFails{false}, helperRegistered{true};
    // The saved mix cannot be read (production login.mm throws for inaccessible, unsafe
    // or invalid routes.json), so requiredConsent() fails.
    bool requiredThrows{false};
    NSString* crash{nil};
    NSArray* required {
        @[]
    };
    NSString* consentStatus{@"authorized"};
    NSDictionary* helperResult{nil};
    NSDictionary* sent{nil};
    NSMutableArray* order{[NSMutableArray array]};
    IdentityEditorOperations op;
    Fixture() {
        fs::create_directory(root);
        op.pending = root / "identity-account-pending.plist";
        op.installed = [this] {
            return available;
        };
        op.registerHelper = [this]() -> NSDictionary* {
            [order addObject:@"E1"];
            return helperApproved
                       ? @{@"ok" : @YES}
                       : @{@"ok" : @NO,
                           @"code" : @"approval-required"};
        };
        op.loginStatus = [this](bool old) {
            return old ? legacy : target;
        };
        op.loginChange = [this](bool old, bool enabled) {
            if (old) {
                assert(!enabled);
                [order addObject:@"legacy-login"];
                ++legacyRemovals;
                if (legacyRetireFails)
                    throw std::runtime_error("Legacy Login Item busy");
                legacy = 0;
            } else if (enabled) {
                assert(fs::exists(op.pending)); // E2 must precede E3.
                NSDictionary* pending = [NSPropertyListSerialization
                    propertyListWithData:[NSData dataWithContentsOfFile:@(op.pending.c_str())]
                                 options:0
                                  format:nil
                                   error:nil];
                assert([pending[@"registeredTarget"] isEqual:@YES]); // Intent before registration.
                [order addObject:@"E3"];
                ++registrations;
                target = afterRegister;
            } else {
                [order addObject:@"target-login"];
                ++targetRemovals;
                target = 0;
            }
        };
        op.registerApp = [this] {
            ++appRegistrations;
            return true;
        };
        op.retireHelper = [this] {
            if (!helperRegistered)
                return;
            [order addObject:@"legacy-helper"];
            ++helperRemovals;
            if (helperRetireFails)
                throw std::runtime_error("Helper retirement busy");
            helperRegistered = false;
        };
        op.helper = [this](NSDictionary* message) -> NSDictionary* {
            if ([message[@"action"] isEqual:@"identity-status"]) {
                [order addObject:@"identity-status"];
                return proof(verified);
            }
            ++requests;
            sent = message;
            [order addObject:@"E5"];
            if (helperResult)
                return helperResult;
            const bool account = [message[@"action"] isEqual:@"identity-account-finish"];
            const bool on = [message[@"loginChoice"] isEqual:@"on"];
            NSMutableDictionary* result = [helperReply(
                account ? (on ? @"account-finish-success" : @"account-finish-success-off")
                        : (on ? @"migrate-success" : @"migrate-success-off")) mutableCopy];
            if (result[@"consentWaived"])
                result[@"consentWaived"] = message[@"consentWaived"] ?: @{};
            return result;
        };
        op.requiredConsent = [this] {
            if (requiredThrows)
                throw std::runtime_error("The saved mix could not be read.");
            return required;
        };
        op.askConsent = [this](NSString* kind, const std::atomic<bool>&) {
            ++prompts;
            [order addObject:@"ask"];
            return @{@"kind" : kind, @"status" : consentStatus, @"detail" : @"fixture"};
        };
        op.checkpoint = [this](NSString* checkpoint) {
            if ([crash isEqual:checkpoint])
                throw Crash{};
        };
    }
    ~Fixture() {
        fs::remove_all(root);
    }
    auto migration() {
        return std::make_unique<IdentityEditorMigration>(op);
    }
};
NSDictionary* prepare(IdentityEditorMigration& m, NSString* choice = @"on", bool account = false) {
    return m.perform(
        @{@"action" : @"prepare",
          @"loginChoice" : choice,
          @"accountFinish" : @(account)});
}
NSDictionary* proceed(IdentityEditorMigration& m) {
    return m.perform(@{@"action" : @"continue", @"allowActivation" : @YES});
}
void preparationAndLoginRows() {
    {
        Fixture f;
        f.available = false;
        auto m = f.migration();
        assert([prepare(*m)[@"code"] isEqual:@"wrong-location"] && f.order.count == 0);
    }
    {
        Fixture f;
        f.helperApproved = false;
        auto m = f.migration();
        auto blocked = prepare(*m, @"off");
        assert([blocked[@"state"] isEqual:@"approval-required"]);
        assert([blocked[@"loginChoice"] isEqual:@"off"]);
        assert(!fs::exists(f.op.pending) && !f.registrations && !f.requests);
    }
    {
        Fixture f;
        f.op.pending = f.root / "missing/pending.plist";
        auto m = f.migration();
        assert([prepare(*m)[@"state"] isEqual:@"failed"]);
        assert(!f.registrations && !f.requests);
    }
    for (int status : {1, 2, 0, 3}) {
        Fixture f;
        f.afterRegister = status;
        auto m = f.migration();
        auto state = prepare(*m);
        assert(!f.requests && !f.prompts);
        if (status == 0)
            assert(f.registrations == 2 && f.appRegistrations == 1);
        else
            assert(f.registrations == 1 && !f.appRegistrations);
        if (status == 2) {
            assert([state[@"notice"][@"code"] isEqual:@"login-item-approval-required"]);
            assert([state[@"steps"][2][@"status"] isEqual:@"needs-approval"]);
        }
        if (status == 0 || status == 3) {
            assert([state[@"notice"][@"code"] isEqual:@"login-item-unavailable"]);
            assert([state[@"loginChoice"] isEqual:@"off"]);
        }
        auto finished = proceed(*m);
        if (status == 2) {
            assert([finished[@"state"] isEqual:@"login-item-approval-required"] && f.requests == 1);
            assert(fs::exists(f.op.pending) && !f.legacyRemovals);
            assert(f.helperRemovals == 1 && !f.helperRegistered);
            f.target = 1;
            finished = proceed(*m);
        }
        assert([finished[@"state"] isEqual:@"complete"]);
        assert(f.requests == 1 && f.legacyRemovals == 1 && f.helperRemovals == 1);
        assert([f.sent[@"loginChoice"] isEqual:status == 0 || status == 3 ? @"off" : @"on"]);
        if (status == 2)
            assert([f.order indexOfObject:@"legacy-helper"] < [f.order
                                                                  indexOfObject:@"legacy-login"]);
        else
            assert([f.order indexOfObject:@"legacy-login"] < [f.order
                                                                 indexOfObject:@"legacy-helper"]);
        assert(!fs::exists(f.op.pending));
    }
    for (int status : {1, 2}) {
        Fixture f;
        f.target = status;
        auto m = f.migration();
        prepare(*m);
        assert(!f.registrations);
        m->perform(@{@"action" : @"cancel"});
        assert(!f.targetRemovals && !f.legacyRemovals);
    }
    {
        Fixture f;
        auto m = f.migration();
        prepare(*m, @"off");
        assert(!f.registrations);
        assert([proceed(*m)[@"state"] isEqual:@"complete"] && f.legacyRemovals == 1);
    }
    {
        Fixture f;
        f.afterRegister = 2;
        auto m = f.migration();
        prepare(*m);
        f.target = 1;
        auto state = m->perform(@{@"action" : @"status"});
        assert([state[@"loginObserved"] isEqual:@"enabled"] &&
               [state[@"steps"][2][@"status"] isEqual:@"done"]);
        assert(!state[@"notice"] && !f.requests && f.registrations == 1);
    }
    {
        Fixture f;
        f.afterRegister = 2;
        auto m = f.migration();
        prepare(*m);
        m->perform(@{@"action" : @"login-choice", @"loginChoice" : @"off"});
        assert([proceed(*m)[@"state"] isEqual:@"complete"] && f.targetRemovals == 1);
        assert([f.sent[@"loginChoice"] isEqual:@"off"]);
    }
}
void consentAndFinalStates() {
    NSDictionary* document = @{
        @"devices" : @[
            @{@"bindings" : @[ @{@"kind" : @"input-device"}, @{@"kind" : @"application"} ]}
        ]
    };
    assert([identityEditorRequiredConsent(@{@"document" : document})
        isEqual:(@[ @"microphone", @"application-capture" ])]);
    assert([identityEditorRequiredConsent(
        @{@"runtime" : @{@"permissions" : @{@"microphone" : @"authorized"}}})
        isEqual:@[ @"microphone" ]]);
    for (NSString* status in @[
             @"denied", @"restricted", @"not-determined", @"unverified", @"timeout", @"cancelled",
             @"engine-unavailable", @"garbage"
         ]) {
        Fixture f;
        f.required = @[ @"microphone", @"application-capture" ];
        f.consentStatus = status;
        auto m = f.migration();
        prepare(*m);
        assert(!f.prompts);
        assert([proceed(*m)[@"state"] isEqual:@"consent-required"] && !f.requests);
        m->perform(@{@"action" : @"ask", @"kind" : @"microphone"});
        assert(f.prompts == 1);
        assert([proceed(*m)[@"state"] isEqual:@"consent-required"] && !f.requests);
        m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
        assert([proceed(*m)[@"state"] isEqual:@"consent-required"] && !f.requests);
        m->perform(@{@"action" : @"waive", @"kind" : @"application-capture"});
        assert([proceed(*m)[@"state"] isEqual:@"complete"] && f.requests == 1);
        assert([f.sent[@"consentWaived"][@"microphone"] isEqual:@YES] &&
               [f.sent[@"consentWaived"][@"application-capture"] isEqual:@YES]);
    }
    {
        Fixture f;
        f.required = @[ @"microphone" ];
        auto m = f.migration();
        prepare(*m, @"on", true);
        m->perform(@{@"action" : @"ask", @"kind" : @"microphone"});
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
        assert([f.sent[@"action"] isEqual:@"identity-account-finish"]);
        assert(!helperReply(@"account-finish-success")[@"identityMigrated"]);
        assert([helperReply(@"account-finish-success")[@"accountDataMigrated"] isEqual:@YES]);
        assert([f.sent[@"consent"][@"microphone"] isEqual:@"authorized"]);
        assert([f.sent[@"allowActivation"] isEqual:@YES]);
    }
    for (NSString* scenario in @[
             @"account-login-approval", @"account-finish-required", @"account-consent-reprompt",
             @"account-waiver-required"
         ]) {
        Fixture f;
        f.helperResult = helperReply(scenario);
        auto m = f.migration();
        prepare(*m, @"on", true);
        auto result = proceed(*m);
        assert([result[@"state"] isEqual:f.helperResult[@"code"]] &&
               [result[@"result"] isEqual:f.helperResult]);
        assert(f.requests == 1 && !f.legacyRemovals && fs::exists(f.op.pending));
        m->perform(@{@"action" : @"status"});
        assert(f.requests == 1);
        if ([scenario isEqual:@"account-waiver-required"]) {
            assert([result[@"requiredConsent"] containsObject:@"microphone"]);
            m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
        }
        f.helperResult = nil;
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
        assert(f.requests == 2 && f.legacyRemovals == 1);
    }
    for (NSString* code in
         @[ @"maintenance-timeout", @"maintenance-interrupted", @"helper-unavailable" ]) {
        Fixture f;
        f.helperResult = @{@"ok" : @NO, @"code" : code};
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:code] && f.requests == 1 && fs::exists(f.op.pending));
        assert(!f.legacyRemovals && !f.helperRemovals);
    }
}
void rollbackAndRetirement() {
    for (int before : {0, 1, 2, 3}) {
        Fixture f;
        f.target = before;
        f.helperResult = @{@"ok" : @NO, @"code" : @"audio-update-rolled-back"};
        auto m = f.migration();
        prepare(*m);
        auto result = proceed(*m);
        assert([result[@"state"] isEqual:@"audio-update-rolled-back"]);
        assert(f.targetRemovals == (before == 0 || before == 3 ? 1 : 0) && !f.legacyRemovals &&
               !f.helperRemovals);
        assert(!fs::exists(f.op.pending));
    }
    {
        Fixture f;
        auto m = f.migration();
        prepare(*m);
        assert([m->perform(@{@"action" : @"cancel"})[@"state"] isEqual:@"cancelled"]);
        assert(f.targetRemovals == 1 && !f.requests && !f.legacyRemovals);
    }
    for (NSString* point in @[ @"E5-replied", @"E5" ]) {
        Fixture f;
        f.crash = point;
        {
            auto m = f.migration();
            prepare(*m);
            try {
                proceed(*m);
                assert(false);
            } catch (const Crash&) {
            }
        }
        assert(fs::exists(f.op.pending) && !f.legacyRemovals && !f.helperRemovals);
        f.crash = nil;
        auto restarted = f.migration();
        auto result = restarted->launchRetry();
        assert([result[@"state"]
            isEqual:[point isEqual:@"E5"] ? @"complete" : @"account-finish-required"]);
        assert(f.requests == 1 && f.helperRemovals == 1);
        if ([point isEqual:@"E5"])
            assert(f.legacyRemovals == 1 && !fs::exists(f.op.pending));
        else {
            assert(f.legacyRemovals == 0 && fs::exists(f.op.pending));
            assert([proceed(*restarted)[@"state"] isEqual:@"complete"]);
            assert([f.sent[@"action"] isEqual:@"identity-account-finish"]);
        }
    }
    // The helper goes quiet, the user quits, and the machine finishes meanwhile
    // (identity-status now proves it). Relaunch is an interrupted update: Recover,
    // never the generic failure the raw helper code would map to.
    for (NSString* code in
         @[ @"maintenance-timeout", @"maintenance-interrupted", @"helper-unavailable" ]) {
        Fixture f;
        f.helperResult = @{@"ok" : @NO, @"code" : code};
        {
            auto m = f.migration();
            prepare(*m);
            assert([proceed(*m)[@"state"] isEqual:code]);
        }
        auto restarted = f.migration();
        auto result = restarted->launchRetry();
        assert([result[@"state"] isEqual:@"recovery-required"]);
        assert([result[@"pendingPhase"] isEqual:@"account-pending"]);
        assert(f.helperRemovals == 1 && !f.legacyRemovals && fs::exists(f.op.pending));
        f.helperResult = nil;
        assert([restarted->perform(@{@"action" : @"recover"})[@"state"] isEqual:@"complete"]);
        assert([f.sent[@"action"] isEqual:@"identity-account-finish"] && f.legacyRemovals == 1);
    }
    {
        Fixture f;
        f.helperRetireFails = true;
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"retirement-pending"] && fs::exists(f.op.pending));
        f.helperRetireFails = false;
        auto restarted = f.migration();
        assert([restarted->launchRetry()[@"state"] isEqual:@"complete"]);
        assert(!fs::exists(f.op.pending) && f.requests == 1);
    }
    {
        Fixture f;
        f.legacyRetireFails = true;
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"retirement-pending"]);
        assert(!f.helperRemovals); // Never remove Setup before the old Login Item.
    }
    {
        Fixture f;
        f.helperResult =
            @{@"ok" : @YES,
              @"identityMigrated" : @YES,
              @"targetIdentityVerified" : @YES};
        auto m = f.migration();
        prepare(*m);
        proceed(*m);
        assert(!f.legacyRemovals &&
               !f.helperRemovals); // identityMigrated alone is not machine proof.
    }
    {
        Fixture f;
        f.verified = false;
        f.crash = @"E5-replied";
        {
            auto m = f.migration();
            prepare(*m);
            try {
                proceed(*m);
            } catch (const Crash&) {
            }
        }
        auto restarted = f.migration();
        assert([restarted->launchRetry()[@"state"] isEqual:@"recovery-required"]);
        assert(!f.legacyRemovals && !f.targetRemovals && !f.helperRemovals && f.requests == 1);
        f.crash = nil;
        restarted->perform(@{@"action" : @"recover"});
        assert(f.requests == 2 && [f.sent[@"action"] isEqual:@"repair"]);
    }
    {
        Fixture f;
        f.legacy = 3;
        auto m = f.migration();
        prepare(*m);
        proceed(*m);
        assert(f.legacyRemovals == 1); // Unknown old status still attempts unregister.
    }
    {
        Fixture f;
        auto m = f.migration();
        m->launchRetry();
        assert(!f.legacyRemovals &&
               f.helperRemovals == 1); // Shared helper only in a dormant account.
    }
}
void committedStatusPublishesBusy() {
    for (bool pendingProof : {false, true}) {
        for (bool throws : {false, true}) {
            Fixture f;
            if (pendingProof) {
                NSMutableDictionary* result = [helperReply(@"migrate-success") mutableCopy];
                result[@"identityMachineMigrated"] = @NO;
                result[@"targetIdentityVerified"] = @NO;
                f.helperResult = result;
            } else {
                f.afterRegister = 2;
            }
            IdentityEditorMigration* current = nullptr;
            bool checking = false;
            auto helper = f.op.helper;
            f.op.helper = [&](NSDictionary* request) -> NSDictionary* {
                if (checking && [request[@"action"] isEqual:@"identity-status"]) {
                    NSDictionary* state = current->snapshot();
                    assert([state[@"state"] isEqual:@"retiring"] && [state[@"busy"] boolValue]);
                    if (throws)
                        throw std::runtime_error("status fixture failure");
                }
                return helper(request);
            };
            auto m = f.migration();
            current = m.get();
            prepare(*m);
            NSDictionary* first = proceed(*m);
            assert([first[@"state"] isEqual:(pendingProof ? @"committed-pending-proof"
                                                          : @"login-item-approval-required")]);
            f.target = 1;
            checking = true;
            NSDictionary* result = proceed(*m);
            assert([result[@"state"] isEqual:(throws ? @"failed" : @"complete")]);
            assert(![result[@"busy"] boolValue]);
        }
    }
}
void reviewRegressions() {
    {
        Fixture f;
        f.helperResult = helperReply(@"account-finish-recovered-machine-commit");
        auto m = f.migration();
        prepare(*m, @"on", true);
        auto complete = proceed(*m);
        assert([complete[@"state"] isEqual:@"complete"]);
        assert([complete[@"result"][@"identityMigrated"] isEqual:@YES] &&
               !complete[@"result"][@"accountDataMigrated"]);
        assert(f.requests == 1 && f.legacyRemovals == 1 && !fs::exists(f.op.pending));
    }
    for (bool restart : {false, true}) {
        Fixture f;
        f.helperResult = helperReply(@"migrate-account-pending-without-proof");
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"committed-pending-proof"]);
        if (restart) {
            m = f.migration();
            assert([m->launchRetry()[@"state"] isEqual:@"committed-pending-proof"]);
        }
        assert([m->perform(@{@"action" : @"cancel"})[@"code"] isEqual:@"recovery-required"]);
        assert(!f.targetRemovals && !f.legacyRemovals && fs::exists(f.op.pending));
        f.verified = true;
        assert([proceed(*m)[@"state"] isEqual:@"account-finish-required"]);
        assert(f.requests == 1 && !f.targetRemovals && !f.legacyRemovals && !f.helperRegistered);
        f.helperResult = nil;
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
        assert([f.sent[@"action"] isEqual:@"identity-account-finish"] && f.requests == 2);
    }

    {
        Fixture f;
        NSMutableDictionary* result = [helperReply(@"migrate-success") mutableCopy];
        result[@"futureOptional"] = NSNull.null;
        f.helperResult = result;
        f.crash = @"E5";
        {
            auto m = f.migration();
            prepare(*m);
            try {
                proceed(*m);
                assert(false);
            } catch (const Crash&) {
            }
        }
        f.crash = nil;
        auto m = f.migration();
        auto complete = m->launchRetry();
        assert([complete[@"state"] isEqual:@"complete"] &&
               complete[@"result"][@"futureOptional"] == NSNull.null);
    }

    {
        Fixture f;
        NSMutableDictionary* deferred = [helperReply(@"account-waiver-required") mutableCopy];
        deferred[@"diagnostic"] = [@"" stringByPaddingToLength:40000
                                                    withString:@"a"
                                               startingAtIndex:0];
        f.helperResult = deferred;
        {
            auto m = f.migration();
            prepare(*m, @"on", true);
            proceed(*m);
            m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
            NSMutableDictionary* committed = [helperReply(@"account-finish-success") mutableCopy];
            committed[@"diagnostic"] = [@"" stringByPaddingToLength:40000
                                                         withString:@"b"
                                                    startingAtIndex:0];
            f.helperResult = committed;
            f.legacyRetireFails = true;
            assert([proceed(*m)[@"state"] isEqual:@"retirement-pending"]);
        }
        assert(fs::file_size(f.op.pending) > 65536);
        f.legacyRetireFails = false;
        auto m = f.migration();
        assert([m->launchRetry()[@"state"] isEqual:@"complete"]);
        assert(!m->snapshot()[@"pendingFileNotice"] && !fs::exists(f.op.pending));
    }

    {
        Fixture f;
        f.crash = @"E5";
        {
            auto m = f.migration();
            prepare(*m);
            try {
                proceed(*m);
            } catch (const Crash&) {
            }
        }
        f.crash = nil;
        f.target = 0;
        f.afterRegister = 3;
        auto m = f.migration();
        auto result = m->launchRetry();
        assert([result[@"state"] isEqual:@"login-item-approval-required"]);
        assert(f.target == 0 && f.registrations == 1);
        assert([result[@"loginChoice"] isEqual:@"on"] && f.legacyRemovals == 0 &&
               fs::exists(f.op.pending));
        assert([result[@"result"][@"identityMigrated"] isEqual:@YES] &&
               [result[@"result"][@"identityMachineMigrated"] isEqual:@YES]);
        m->perform(@{@"action" : @"login-choice", @"loginChoice" : @"off"});
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
    }

    {
        Fixture f;
        f.helperResult = helperReply(@"account-finish-idempotent");
        auto m = f.migration();
        prepare(*m, @"off", true);
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
    }
    {
        Fixture f;
        f.helperResult = helperReply(@"migrate-account-pending");
        assert([f.helperResult[@"identityMigrated"] isEqual:@YES] &&
               [f.helperResult[@"ok"] isEqual:@NO]);
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"account-finish-required"]);
        assert(fs::exists(f.op.pending) && !f.legacyRemovals);
        assert([m->perform(@{@"action" : @"cancel"})[@"code"] isEqual:@"recovery-required"]);
        f.helperResult = nil;
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
        assert([f.sent[@"action"] isEqual:@"identity-account-finish"]);
    }

    {
        Fixture f;
        f.required = @[ @"microphone" ];
        auto m = f.migration();
        prepare(*m);
        assert([m->perform(
            @{@"action" : @"recover",
              @"allowActivation" : @YES})[@"code"] isEqual:@"invalid-identity-transition"]);
        assert(!f.requests); // E4 cannot be bypassed with recover in prepared.
    }
    for (bool account : {false, true}) {
        Fixture f;
        NSMutableDictionary* unverified =
            [helperReply(account ? @"account-finish-success" : @"migrate-success") mutableCopy];
        unverified[@"identityMachineMigrated"] = @NO;
        unverified[@"targetIdentityVerified"] = @NO;
        f.helperResult = unverified;
        auto m = f.migration();
        prepare(*m, @"on", account);
        assert([proceed(*m)[@"state"] isEqual:@"committed-pending-proof"]);
        assert([m->perform(@{@"action" : @"cancel"})[@"code"] isEqual:@"recovery-required"]);
        assert(!f.targetRemovals && !f.legacyRemovals && f.requests == 1);
        f.verified = false;
        assert([m->launchRetry()[@"state"] isEqual:@"committed-pending-proof"]);
        f.verified = true;
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
        assert(f.requests == 1 && !f.targetRemovals && !fs::exists(f.op.pending));
    }
    {
        Fixture f;
        f.crash = @"E2";
        {
            auto m = f.migration();
            try {
                prepare(*m);
                assert(false);
            } catch (const Crash&) {
            }
        }
        assert(!f.registrations);
        f.crash = nil;
        f.required = @[ @"microphone" ];
        auto m = f.migration();
        m->launchRetry();
        assert(!f.legacyRemovals && fs::exists(f.op.pending) && !f.registrations);
        m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
        assert(f.registrations == 1 && f.legacyRemovals == 1);
        assert([f.order indexOfObject:@"E3"] < [f.order indexOfObject:@"E5"]);
        assert([f.order indexOfObject:@"E3"] < [f.order indexOfObject:@"legacy-login"]);
    }
    {
        Fixture f;
        auto m = f.migration();
        prepare(*m);
        f.target = 0;
        f.afterRegister = 2;
        assert([proceed(*m)[@"state"] isEqual:@"login-item-approval-required"]);
        assert(!f.legacyRemovals && fs::exists(f.op.pending));
        m->perform(@{@"action" : @"login-choice", @"loginChoice" : @"off"});
        auto completed = proceed(*m);
        assert([completed[@"state"] isEqual:@"complete"] && f.legacyRemovals == 1 && f.target == 0);
        assert([completed[@"steps"][2][@"status"] isEqual:@"skipped"]);
    }
    {
        Fixture f;
        auto exchange = f.op.helper;
        IdentityEditorMigration* active = nullptr;
        int observed = 0;
        f.op.helper = [&](NSDictionary* message) {
            NSDictionary* result = exchange(message);
            ++observed;
            active->observeResult(result); // Actual production synchronous re-entry.
            active->perform(@{@"action" : @"status"});
            return result;
        };
        auto m = f.migration();
        active = m.get();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"complete"] && f.requests == 1 && observed == 1);
        m->launchRetry();
        assert(observed == 2);
    }
    for (bool restart : {false, true}) {
        Fixture f;
        f.helperResult = helperReply(@"account-waiver-required");
        auto m = f.migration();
        prepare(*m, @"on", true);
        proceed(*m);
        if (restart) {
            m = f.migration();
            m->launchRetry();
        }
        assert(fs::exists(f.op.pending) && !f.legacyRemovals);
        m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
        f.helperResult = nil;
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
        assert([f.sent[@"consentWaived"][@"microphone"] isEqual:@YES]);
    }
}
void cancelDuringConsent() {
    Fixture f;
    f.required = @[ @"microphone" ];
    auto entered = dispatch_semaphore_create(0);
    f.op.askConsent = [entered](NSString* kind, const std::atomic<bool>& running) {
        dispatch_semaphore_signal(entered);
        for (int i = 0; running.load() && i < 1000; ++i)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        assert(!running.load());
        return @{@"kind" : kind, @"status" : @"cancelled"};
    };
    auto m = f.migration();
    prepare(*m);
    std::thread ask([&] {
        @autoreleasepool {
            assert([m->perform(@{@"action" : @"ask", @"kind" : @"microphone"})[@"state"]
                isEqual:@"awaiting-choices"]);
        }
    });
    assert(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert([m->perform(@{@"action" : @"status"})[@"state"] isEqual:@"asking-consent"]);
    m->perform(@{@"action" : @"cancel"});
    ask.join();
    assert(!f.requests && f.targetRemovals == 0 && !f.legacyRemovals && fs::exists(f.op.pending));
    assert([m->snapshot()[@"consent"][@"microphone"] isEqual:@"unverified"]);
    assert([m->perform(@{@"action" : @"cancel"})[@"state"] isEqual:@"cancelled"]);
    assert(!fs::exists(f.op.pending) && f.targetRemovals == 1);
}
void pendingSafety() {
    for (int kind : {0, 1, 2}) {
        Fixture f;
        if (kind == 0)
            fs::create_symlink(f.root / "other", f.op.pending);
        if (kind == 1) {
            std::ofstream(f.op.pending) << "not a plist";
            fs::create_hard_link(f.op.pending, f.root / "other");
        }
        if (kind == 2) {
            int result = mkfifo(f.op.pending.c_str(), 0600);
            assert(result == 0);
        }
        auto m = f.migration();
        auto result = m->launchRetry();
        assert([result[@"notice"][@"code"] isEqual:@"identity-account-pending-quarantined"]);
        assert(!fs::exists(fs::symlink_status(f.op.pending)));
        assert(
            fs::exists(fs::symlink_status(std::string([result[@"notice"][@"path"] UTF8String]))));
        assert(!f.requests && !f.registrations && !f.targetRemovals && !f.legacyRemovals &&
               f.helperRemovals == 1);
        assert([prepare(*m)[@"state"] isEqual:@"awaiting-choices"]);
        assert([m->perform(@{@"action" : @"cancel"})[@"state"] isEqual:@"cancelled"]);
    }
    {
        Fixture f;
        f.required = @[ @"microphone" ];
        {
            auto m = f.migration();
            prepare(*m);
        }
        auto restarted = f.migration();
        f.verified = false;
        restarted->launchRetry();
        assert([proceed(*restarted)[@"state"] isEqual:@"consent-required"] && !f.requests);
    }
}
// A prepared record exists, then launch cannot read the saved mix. Native recover is
// refused for a prepared record and native cancel is accepted, so the interface must
// offer Start over (cancelAvailable in migration.js derives it from pendingPhase).
// Every other durable phase rejects cancel with recovery-required.
void launchReadFailure() {
    {
        Fixture f;
        f.verified = false;
        {
            auto m = f.migration();
            assert([prepare(*m, @"off")[@"pendingPhase"] isEqual:@"prepared"]);
            assert(fs::exists(f.op.pending));
        }
        f.requiredThrows = true;
        auto restarted = f.migration();
        auto result = restarted->launchRetry();
        assert([result[@"state"] isEqual:@"recovery-required"]);
        assert([result[@"pendingPhase"] isEqual:@"prepared"]);
        assert(fs::exists(f.op.pending) && !f.requests && !f.legacyRemovals);
        NSDictionary* recover = restarted->perform(
            @{@"action" : @"recover",
              @"allowActivation" : @NO});
        assert([recover[@"ok"] isEqual:@NO] &&
               [recover[@"code"] isEqual:@"invalid-identity-transition"]);
        assert(fs::exists(f.op.pending) && !f.requests);
        NSDictionary* cancel = restarted->perform(@{@"action" : @"cancel"});
        assert([cancel[@"state"] isEqual:@"cancelled"] && !cancel[@"ok"]);
        assert(!fs::exists(f.op.pending) && !f.requests && !f.legacyRemovals);
        // Once the saved mix can be read again, a fresh update starts.
        f.requiredThrows = false;
        assert([prepare(*restarted)[@"state"] isEqual:@"awaiting-choices"]);
    }
    // The other durable phases: cancel is rejected and the record is kept.
    for (NSString* phase : @[ @"requesting", @"account-pending" ]) {
        Fixture f;
        f.helperResult = @{@"ok" : @NO, @"code" : @"maintenance-timeout"};
        {
            auto m = f.migration();
            prepare(*m);
            assert([proceed(*m)[@"pendingPhase"] isEqual:@"requesting"]);
        }
        auto restarted = f.migration();
        if ([phase isEqual:@"account-pending"]) {
            auto result = restarted->launchRetry(); // The helper finished meanwhile.
            assert([result[@"state"] isEqual:@"recovery-required"]);
            assert([result[@"pendingPhase"] isEqual:@"account-pending"]);
        } else {
            f.verified = false;
            auto result = restarted->launchRetry();
            assert([result[@"state"] isEqual:@"recovery-required"]);
            assert([result[@"pendingPhase"] isEqual:@"requesting"]);
        }
        NSDictionary* cancel = restarted->perform(@{@"action" : @"cancel"});
        assert([cancel[@"ok"] isEqual:@NO] && [cancel[@"code"] isEqual:@"recovery-required"]);
        assert(fs::exists(f.op.pending));
    }
}
void corruptReplyMetadata() {
    Fixture f;
    {
        auto m = f.migration();
        prepare(*m);
    }
    NSData* bytes = [NSData dataWithContentsOfFile:@(f.op.pending.c_str())];
    NSMutableDictionary* record =
        [[NSPropertyListSerialization propertyListWithData:bytes options:0 format:nil
                                                     error:nil] mutableCopy];
    record[@"lastResult"] = [@"invalid JSON" dataUsingEncoding:NSUTF8StringEncoding];
    NSData* bad = [NSPropertyListSerialization dataWithPropertyList:record
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                            options:0
                                                              error:nil];
    assert([bad writeToFile:@(f.op.pending.c_str()) atomically:YES]);
    chmod(f.op.pending.c_str(), 0600);
    auto m = f.migration();
    auto result = m->launchRetry();
    assert([result[@"notice"][@"code"] isEqual:@"identity-account-pending-quarantined"]);
    assert(f.helperRemovals == 1 && !f.legacyRemovals);
}
void validation() {
    for (NSDictionary* request in @[
             @{}, @{@"action" : @"execute"}, @{@"action" : @"prepare"},
             @{@"action" : @"prepare",
               @"loginChoice" : @YES},
             @{@"action" : @"continue",
               @"allowActivation" : @1},
             @{@"action" : @"prepare",
               @"loginChoice" : @"on",
               @"accountFinish" : @0},
             @{@"action" : @"ask", @"kind" : @"camera"},
             @{@"action" : @"waive", @"kind" : @"microphone", @"consent" : @"authorized"},
             @{@"action" : @"status", @"pending" : @"/tmp/arbitrary"}
         ])
        assert(
            [validateIdentityEditorRequest(request)[@"code"] isEqual:@"invalid-identity-request"]);
    Fixture f;
    auto m = f.migration();
    NSDictionary* initial = m->perform(@{@"action" : @"status"});
    assert([initial[@"legacyLoginKnown"] isEqual:@YES]);
    assert([initial[@"legacyLoginObserved"] isEqual:@"enabled"]);
    f.legacy = 3;
    initial = m->perform(@{@"action" : @"status"});
    assert([initial[@"legacyLoginKnown"] isEqual:@NO]);
    assert([initial[@"legacyLoginObserved"] isEqual:@"unavailable"]);
    assert([initial[@"loginChoice"] isEqual:@"on"]);
    assert(f.requests == 0 && f.registrations == 0);
    assert([m->perform(@{@"action" : @"continue"})[@"code"] isEqual:@"identity-not-prepared"]);
    prepare(*m);
    assert([m->perform(@{@"action" : @"ask", @"kind" : @"microphone"})[@"code"]
        isEqual:@"invalid-identity-transition"]);
    assert([prepare(*m)[@"state"] isEqual:@"awaiting-choices"]);
    assert(identityLegacyLoginExit(true, false, false));
    assert(identityLegacyLoginExit(false, true, true));
    assert(!identityLegacyLoginExit(false, true, false));
    assert(!identityLegacyLoginExit(false, false, true));
}
void seamRegressions() {
    {
        Fixture f;
        f.verified = false;
        f.required = @[ @"microphone" ];
        {
            auto m = f.migration();
            prepare(*m, @"off");
            m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
        }
        auto resumed = f.migration();
        NSDictionary* state = resumed->launchRetry();
        assert([state[@"state"] isEqual:@"awaiting-choices"]);
        assert([state[@"pendingPhase"] isEqual:@"prepared"]);
        assert([state[@"loginChoice"] isEqual:@"off"]);
        assert([state[@"consentWaived"][@"microphone"] isEqual:@YES]);
        assert(f.registrations == 0 && f.targetRemovals == 0);
        assert([resumed->perform(@{@"action" : @"ask", @"kind" : @"microphone"})[@"state"]
            isEqual:@"awaiting-choices"]);
        assert([prepare(*resumed, @"on")[@"loginChoice"] isEqual:@"on"]);
        assert(f.registrations == 1);
    }
    {
        Fixture f;
        f.verified = false;
        {
            auto m = f.migration();
            prepare(*m, @"on");
        }
        const int before = f.registrations;
        f.target = 0; // User removed the item before relaunch.
        auto resumed = f.migration();
        NSDictionary* state = resumed->launchRetry();
        assert([state[@"state"] isEqual:@"awaiting-choices"]);
        assert([state[@"loginObserved"] isEqual:@"not-registered"]);
        assert(f.target == 0 && f.registrations == before);
        proceed(*resumed);
        assert(f.registrations == before + 1);
    }
    {
        Fixture f;
        f.helperResult = @{
            @"ok" : @NO,
            @"code" : @"consent-reprompt-expected",
            @"preMigrationConsentRequired" : @YES,
            @"requiredConsent" : @[ @"microphone" ]
        };
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = proceed(*m);
        assert([state[@"pendingPhase"] isEqual:@"prepared"]);
        assert([state[@"requiredConsent"] containsObject:@"microphone"]);
        assert([state[@"consent"][@"microphone"] isEqual:@"unverified"]);
        assert([m->perform(@{@"action" : @"ask", @"kind" : @"microphone"})[@"state"]
            isEqual:@"awaiting-choices"]);
    }
    {
        Fixture f;
        f.helperResult = @{
            @"ok" : @NO,
            @"code" : @"activation-required",
            @"activationRequired" : @YES,
            @"rollbackCompleted" : @YES
        };
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = proceed(*m);
        assert([state[@"pendingPhase"] isEqual:@"requesting"] && fs::exists(f.op.pending));
        f.helperResult =
            @{@"ok" : @YES,
              @"code" : @"identity-recovered",
              @"rollbackCompleted" : @YES};
        m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        assert([f.sent[@"action"] isEqual:@"repair"] && [f.sent[@"allowActivation"] isEqual:@YES]);
        assert(!fs::exists(f.op.pending));
    }
    {
        Fixture f;
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"activation-required",
              @"activationRequired" : @YES};
        auto m = f.migration();
        NSDictionary* result = m->perform(@{@"action" : @"recover", @"allowActivation" : @NO});
        assert([result[@"state"] isEqual:@"activation-required"]);
        assert([f.sent[@"action"] isEqual:@"repair"] && [f.sent[@"allowActivation"] isEqual:@NO]);
    }
    {
        Fixture f;
        f.verified = false;
        {
            auto prepared = f.migration();
            prepare(*prepared);
        }
        auto entered = dispatch_semaphore_create(0);
        auto release = dispatch_semaphore_create(0);
        auto helper = f.op.helper;
        f.op.helper = [helper, entered, release](NSDictionary* request) {
            if ([request[@"action"] isEqual:@"identity-status"]) {
                dispatch_semaphore_signal(entered);
                dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
            }
            return helper(request);
        };
        auto resumed = f.migration();
        std::thread retry([&] {
            @autoreleasepool {
                resumed->launchRetry();
            }
        });
        assert(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) ==
               0);
        NSDictionary* pending = resumed->perform(@{@"action" : @"status"});
        assert([pending[@"state"] isEqual:@"preparing"] &&
               [pending[@"pendingPhase"] isEqual:@"prepared"]);
        dispatch_semaphore_signal(release);
        retry.join();
        assert([resumed->snapshot()[@"state"] isEqual:@"awaiting-choices"]);
    }
    {
        Fixture f;
        auto entered = dispatch_semaphore_create(0);
        auto release = dispatch_semaphore_create(0);
        auto helper = f.op.helper;
        f.op.helper = [helper, entered, release](NSDictionary* request) {
            if ([request[@"action"] isEqual:@"identity-status"]) {
                dispatch_semaphore_signal(entered);
                dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
            }
            return helper(request);
        };
        auto m = f.migration();
        std::thread retry([&] {
            @autoreleasepool {
                m->launchRetry();
            }
        });
        assert(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) ==
               0);
        NSDictionary* healthy = m->perform(@{@"action" : @"status"});
        assert([healthy[@"state"] isEqual:@"idle"] && [healthy[@"launchRetrying"] isEqual:@YES]);
        assert([m->perform(@{@"action" : @"prepare", @"loginChoice" : @"on"})[@"code"]
            isEqual:@"busy"]);
        m->observeResult(proof());
        assert(f.helperRemovals == 0);
        dispatch_semaphore_signal(release);
        retry.join();
        assert(![m->snapshot()[@"state"] isEqual:@"preparing"]);
    }
}
int fixtureRunner() {
    Fixture f;
    f.required = @[ @"microphone", @"application-capture" ];
    auto m = f.migration();
    std::string line;
    while (std::getline(std::cin, line)) {
        @autoreleasepool {
            NSData* data = [NSData dataWithBytes:line.data() length:line.size()];
            id request = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSDictionary* result = m->perform(request);
            NSData* bytes = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
            std::fwrite(bytes.bytes, 1, bytes.length, stdout);
            std::putchar('\n');
            std::fflush(stdout);
        }
    }
    return 0;
}
} // namespace
int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc == 2 && std::string_view(argv[1]) == "--bridge-fixture")
            return fixtureRunner();
        assert(argc == 1);
        preparationAndLoginRows();
        consentAndFinalStates();
        rollbackAndRetirement();
        validation();
        pendingSafety();
        corruptReplyMetadata();
        launchReadFailure();
        cancelDuringConsent();
        committedStatusPublishesBusy();
        reviewRegressions();
        seamRegressions();
        std::puts("PASS: editor E1-E7, all Login Item statuses, per-kind consent, final helper "
                  "states, rollback and launch recovery");
    }
}
