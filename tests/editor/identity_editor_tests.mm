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
    NSString* boot{@"test-boot-1"};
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
        op.bootSession = [this] {
            return boot;
        };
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
        NSDictionary* value = proceed(*m);
        assert([value[@"state"] isEqual:@"outcome-unknown"] &&
               [value[@"result"][@"code"] isEqual:code] && f.requests == 1 &&
               fs::exists(f.op.pending));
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
        assert([result[@"state"] isEqual:@"update-rolled-back"]);
        assert([result[@"failedAttempt"][@"attemptCount"] isEqual:@1]);
        assert(fs::exists(f.op.pending));
        m->perform(@{@"action" : @"cancel"});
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
            assert([proceed(*m)[@"state"] isEqual:@"outcome-unknown"]);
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
        assert(f.helperRemovals == 1); // Diagnose Setup even when the old Login Item failed.
        assert([m->perform(@{@"action" : @"continue"})[@"state"] isEqual:@"retirement-pending"]);
        assert(fs::exists(f.op.pending));
        f.legacyRetireFails = false;
        assert([m->perform(@{@"action" : @"continue"})[@"state"] isEqual:@"complete"]);
        assert(!fs::exists(f.op.pending) && f.requests == 1);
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
        assert([restarted->launchRetry()[@"state"] isEqual:@"outcome-unknown"]);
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
        assert(f.legacyRemovals == 0); // Not found is already retired from this identity's view.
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
            assert([result[@"state"] isEqual:(throws ? @"retirement-pending" : @"complete")]);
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
            assert([result[@"state"] isEqual:@"outcome-unknown"]);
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
        assert(fs::exists(f.op.pending)); // Retain the failed-attempt stop after restore.
        assert([m->snapshot()[@"state"] isEqual:@"update-rolled-back"]);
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
#if defined(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
void diagnosticResume() {
    Fixture f;
    f.required = @[ @"microphone" ];
    auto m = f.migration();
    m->perform(@{@"action" : @"prepare", @"loginChoice" : @"off"});
    m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
    auto* saved = [NSData dataWithContentsOfFile:@(f.op.pending.c_str())];
    const auto requests = f.requests;
    const auto order = f.order.count;
    auto resumed = f.migration();
    auto* snapshot = resumed->diagnosticResume();
    assert([snapshot[@"state"] isEqual:@"awaiting-choices"]);
    assert([snapshot[@"loginChoice"] isEqual:@"off"]);
    assert([snapshot[@"consentWaived"][@"microphone"] isEqual:@YES]);
    assert(f.requests == requests && f.order.count == order && !f.prompts);
    assert([saved isEqual:[NSData dataWithContentsOfFile:@(f.op.pending.c_str())]]);
    f.helperResult = @{@"ok" : @NO, @"code" : @"maintenance-timeout"};
    resumed->perform(@{@"action" : @"continue"});
    auto uncertain = f.migration();
    assert([uncertain->diagnosticResume()[@"pendingPhase"] isEqual:@"requesting"]);
    f.helperResult = @{@"ok" : @NO, @"code" : @"activation-required"};
    uncertain->perform(@{@"action" : @"recover"});
    assert([f.sent[@"action"] isEqual:@"repair"]);
    assert([f.sent[@"consentWaived"][@"microphone"] isEqual:@YES] && !f.prompts);

    [@"invalid" writeToFile:@(f.op.pending.c_str())
                 atomically:NO
                   encoding:NSUTF8StringEncoding
                      error:nil];
    auto invalid = f.migration();
    assert([invalid->diagnosticResume()[@"ok"] isEqual:@NO]);
    assert(fs::exists(f.op.pending));
    assert(std::distance(fs::directory_iterator(f.root), fs::directory_iterator{}) == 1);
}
#endif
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
void p6SeamRegressions() {
    // Polling sees a descriptive busy phase while the synchronous helper waits.
    for (bool activation : {false, true}) {
        Fixture f;
        IdentityEditorMigration* current = nullptr;
        auto helper = f.op.helper;
        f.op.helper = [helper, &current, activation](NSDictionary* message) {
            if ([message[@"action"] isEqual:@"migrate"]) {
                NSDictionary* state = current->snapshot();
                assert([state[@"progress"][@"state"] isEqual:@"migrating"]);
                assert([state[@"progress"][@"phase"]
                    isEqual:activation ? @"audio-restarting" : @"updating"]);
                assert([state[@"progress"][@"elapsed"] doubleValue] >= 0);
            }
            return helper(message);
        };
        auto m = f.migration();
        current = m.get();
        prepare(*m);
        NSDictionary* state = m->perform(
            @{@"action" : @"continue",
              @"allowActivation" : @(activation)});
        assert([state[@"state"] isEqual:@"complete"] && !state[@"progress"]);
    }
    // T4: a prepared record survives a process restart with known login and waiver.
    {
        Fixture f;
        f.verified = false;
        f.required = @[ @"microphone" ];
        f.consentStatus = @"denied";
        auto m = f.migration();
        prepare(*m);
        m->perform(@{@"action" : @"ask", @"kind" : @"microphone"});
        m->perform(@{@"action" : @"waive", @"kind" : @"microphone"});
        m = f.migration();
        NSDictionary* state = m->launchRetry();
        assert([state[@"legacyLoginKnown"] isEqual:@YES]);
        for (NSUInteger i : {0, 1, 2, 3})
            assert([state[@"steps"][i][@"status"] isEqual:@"done"]);
        state = m->perform(@{@"action" : @"ask", @"kind" : @"microphone"});
        assert([state[@"consentWaived"][@"microphone"] isEqual:@YES]);
        assert([state[@"steps"][3][@"status"] isEqual:@"done"]);
    }
    // T1: cleaning an older pre-activation attempt is neutral and can continue.
    {
        Fixture f;
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"identity-recovered",
              @"rollbackCompleted" : @YES};
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = proceed(*m);
        assert([state[@"state"] isEqual:@"identity-recovered"]);
        assert(
            !state[@"failedAttempt"]); // Old pre-activation cleanup is not our failed activation.
        assert([state[@"steps"][4][@"status"] isEqual:@"pending"]);
        state = prepare(*m);
        assert([state[@"choicesKept"] isEqual:@YES]);
        assert([state[@"steps"][4][@"status"] isEqual:@"pending"]);
        f.helperResult = nil;
        assert([proceed(*m)[@"state"] isEqual:@"complete"]);
    }
    // T2: the first reload is an expected checkpoint, never a refusal.
    {
        Fixture f;
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"activation-required",
              @"activationRequired" : @YES};
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = m->perform(@{@"action" : @"continue"});
        assert([state[@"steps"][4][@"status"] isEqual:@"waiting"]);
        assert(!state[@"failedAttempt"]);
    }
    // T3/F1/C5: rollback, restore ok without a code, relaunch, explicit retry,
    // second rollback, and an absolute native retry cap (even forged requests).
    {
        Fixture f;
        f.verified = false;
        NSDictionary* rollback = @{
            @"ok" : @NO,
            @"code" : @"activation-required",
            @"activationRequired" : @YES,
            @"rollbackCompleted" : @YES,
            @"cause" : @"The validation device was not visible in the public audio catalog.",
            @"lastStep" : @"identity-user-started"
        };
        f.helperResult = rollback;
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = proceed(*m);
        assert([state[@"state"] isEqual:@"legacy-reload-required"]);
        assert([state[@"steps"][6][@"status"] isEqual:@"done"]);
        assert([state[@"failedAttempt"][@"attemptCount"] isEqual:@1]);
        m = f.migration();
        assert([m->launchRetry()[@"state"] isEqual:@"legacy-reload-required"]);
        f.helperResult = @{@"ok" : @YES}; // Real repair success has NO code.
        state = m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        assert([state[@"result"][@"ok"] isEqual:@YES]);
        assert([state[@"state"] isEqual:@"update-rolled-back"]);
        assert([state[@"pendingPhase"] isEqual:@"prepared"]);
        assert([state[@"failedAttempt"][@"cause"] isEqual:rollback[@"cause"]]);
        const int calls = f.requests;
        proceed(*m); // A normal Continue MUST NOT reload again.
        prepare(*m); // Nor can prepare erase the stop.
        assert(f.requests == calls);
        m = f.migration();
        state = m->launchRetry();
        assert([state[@"failedAttempt"][@"attemptCount"] isEqual:@1]);
        f.helperResult = rollback;
        state = m->perform(
            @{@"action" : @"continue",
              @"allowActivation" : @YES,
              @"retryFailedAttempt" : @YES});
        assert(f.requests == calls + 1);
        assert([state[@"failedAttempt"][@"attemptCount"] isEqual:@2]);
        f.helperResult = @{@"ok" : @YES};
        m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        const int capped = f.requests;
        m->perform(
            @{@"action" : @"continue",
              @"allowActivation" : @YES,
              @"retryFailedAttempt" : @YES});
        assert(f.requests == capped);
        m->perform(@{@"action" : @"cancel"});
        assert(!fs::exists(f.op.pending) && !m->snapshot()[@"failedAttempt"]);
    }
    // F1 without a prior failed marker: success must precede any failed fallback.
    {
        Fixture f;
        f.helperResult = @{@"ok" : @NO, @"code" : @"maintenance-timeout"};
        auto m = f.migration();
        prepare(*m);
        m->perform(@{@"action" : @"continue"});
        f.helperResult = @{@"ok" : @YES};
        assert([m->perform(@{@"action" : @"recover"})[@"state"] isEqual:@"identity-restored"]);
    }
    // An activation reply can be lost before its failed marker is saved. The
    // pre-send intent must survive; a successful repair cannot erase the stop.
    {
        Fixture f;
        f.helperResult = @{@"ok" : @NO, @"code" : @"maintenance-timeout"};
        auto m = f.migration();
        prepare(*m);
        m->perform(@{@"action" : @"continue"});
        f.required = @[ @"microphone" ];
        NSDictionary* state = m->perform(@{@"action" : @"recover"});
        assert([state[@"state"] isEqual:@"consent-required"]);
        assert([state[@"steps"][3][@"status"] isEqual:@"waiting"]);
        assert([state[@"steps"][4][@"status"] isEqual:@"pending"]);
    }
    {
        Fixture f;
        f.verified = false;
        f.helperResult = @{@"ok" : @NO, @"rollbackCompleted" : @YES, @"activationRequired" : @YES};
        f.crash = @"E5-replied";
        auto m = f.migration();
        prepare(*m);
        try {
            proceed(*m);
            assert(false);
        } catch (const Crash&) {
        }
        f.crash = nil;
        m = f.migration();
        assert([m->launchRetry()[@"state"] isEqual:@"outcome-unknown"]);
        f.helperResult = @{@"ok" : @YES};
        NSDictionary* state = m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        assert([state[@"state"] isEqual:@"update-rolled-back"]);
        assert([state[@"failedAttempt"][@"attemptCount"] isEqual:@1]);
        const int before = f.requests;
        proceed(*m);
        assert(f.requests == before);
    }
}
void p7RetirementRegressions() {
    {
        Fixture f;
        f.afterRegister = 2;
        int unregisters = 0, observations = 0;
        f.op.retireLegacy = [&](bool setup, bool observeOnly) {
            if (setup)
                observeOnly ? ++observations : ++unregisters;
            return @{
                @"before" : setup ? @1 : @0,
                @"after" : setup ? @1 : @0,
                @"attempted" : @(setup && !observeOnly),
                @"ok" : @YES,
                @"legacyItemsRemain" : @(setup),
                @"outcome" : observeOnly ? @"observed"
                : setup                  ? @"legacy-items-remain"
                                         : @"absent"
            };
        };
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"login-item-approval-required"]);
        assert(unregisters == 1);
        m = f.migration();
        assert([m->launchRetry()[@"state"] isEqual:@"login-item-approval-required"]);
        assert(unregisters == 1 && observations == 1);
        f.target = 1;
        assert([proceed(*m)[@"state"] isEqual:@"legacy-items-remain"]);
        assert(unregisters == 1 && observations == 1 && !fs::exists(f.op.pending));
    }
    for (bool badVersion : {false, true}) {
        Fixture f;
        const auto path = f.root / "identity-account-retirement.plist";
        NSDictionary* invalid = @{
            @"version" : badVersion ? @99 : @1,
            @"uid" : @(getuid()),
            @"retirementId" : @"fixture",
            @"noticeDelivered" : @YES,
            @"accountCommitted" : @YES,
            @"legacyItemsRemain" : @YES,
            @"legacyRetirement" : badVersion ? @{} : @{@"login" : @"not an item"}
        };
        NSData* bytes =
            [NSPropertyListSerialization dataWithPropertyList:invalid
                                                       format:NSPropertyListBinaryFormat_v1_0
                                                      options:0
                                                        error:nil];
        assert([bytes writeToFile:@(path.c_str()) atomically:YES]);
        chmod(path.c_str(), 0600);
        auto m = f.migration();
        NSDictionary* state = m->perform(@{@"action" : @"status"});
        assert(state[@"legacyRetirementReceiptError"]);
        assert([state[@"state"] isEqual:@"idle"]);
        assert(f.legacyRemovals == 0 && f.helperRemovals == 0 && f.requests == 0);
        assert([bytes isEqual:[NSData dataWithContentsOfFile:@(path.c_str())]]);
    }
    {
        Fixture f;
        f.helperApproved = false;
        auto m = f.migration();
        assert([prepare(*m)[@"state"] isEqual:@"approval-required"]);
        assert(!fs::exists(f.op.pending) &&
               !fs::exists(f.root / "identity-account-retirement.plist"));
        assert(!f.legacyRemovals && !f.helperRemovals && !f.requests);
    }
    {
        Fixture f;
        f.legacyRetireFails = true;
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"retirement-pending"]);
        const int removals = f.legacyRemovals;
        auto helper = f.op.helper;
        f.op.helper = [helper](NSDictionary* request) {
            if ([request[@"action"] isEqual:@"identity-status"])
                return @{
                    @"ok" : @NO,
                    @"identityMachineMigrated" : @YES,
                    @"targetIdentityVerified" : @YES,
                    @"code" : @"helper-failed"
                };
            return helper(request);
        };
        auto resumed = f.migration();
        NSDictionary* failed = resumed->launchRetry();
        assert([failed[@"state"] isEqual:@"retirement-pending"]);
        assert([failed[@"result"][@"ok"] isEqual:@NO]);
        assert(fs::exists(f.op.pending) && f.legacyRemovals == removals);
        assert(!fs::exists(f.root / "identity-account-retirement.plist"));
    }
    {
        Fixture f;
        int unregisters = 0, observations = 0;
        f.op.retireLegacy = [&](bool, bool observeOnly) {
            observeOnly ? ++observations : ++unregisters;
            return @{
                @"before" : @1,
                @"after" : @1,
                @"attempted" : @(!observeOnly),
                @"ok" : @YES,
                @"legacyItemsRemain" : @YES,
                @"outcome" : observeOnly ? @"observed" : @"legacy-items-remain"
            };
        };
        f.crash = @"E6-retirement-recorded";
        auto m = f.migration();
        prepare(*m);
        try {
            proceed(*m);
            assert(false);
        } catch (const Crash&) {
        }
        assert(fs::exists(f.op.pending) && unregisters == 2);
        f.crash = nil;
        m = f.migration();
        assert([m->launchRetry()[@"state"] isEqual:@"complete"]);
        assert(!fs::exists(f.op.pending) && unregisters == 2 && observations == 2);
    }
    for (bool remains : {false, true}) {
        Fixture f;
        int removals = 0, observations = 0;
        f.op.retireLegacy = [&](bool setup, bool observeOnly) {
            observeOnly ? ++observations : ++removals;
            NSMutableDictionary* item = [@{
                @"before" : remains ? @1 : @3,
                @"after" : remains ? @1 : @3,
                @"attempted" : @(!observeOnly && remains),
                @"ok" : @YES,
                @"legacyItemsRemain" : @(remains),
                @"outcome" : observeOnly ? @"observed"
                : remains                ? @"legacy-items-remain"
                                         : @"absent",
                // Absence/observation is not an unregister error.
                @"unregisterOK" : @NO
            } mutableCopy];
            if (remains && !observeOnly)
                item[@"error"] = @{
                    @"domain" : @"SMAppServiceErrorDomain",
                    @"code" : setup ? @113 : @1,
                    @"description" : @"Operation not permitted"
                };
            return item;
        };
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = proceed(*m);
        assert([state[@"state"] isEqual:remains ? @"legacy-items-remain" : @"complete"]);
        assert([state[@"result"][@"ok"] isEqual:@YES]);
        assert([state[@"result"][@"accountCommitted"] isEqual:@YES]);
        assert([state[@"result"][@"identityMachineMigrated"] isEqual:@YES]);
        assert([state[@"result"][@"targetIdentityVerified"] isEqual:@YES]);
        assert(state[@"legacyRetirement"][@"login"] && state[@"legacyRetirement"][@"setup"]);
        assert(!fs::exists(f.op.pending) && removals == 2);
        assert(fs::exists(f.root / "identity-account-retirement.plist"));
        assert(!state[@"pendingPhase"]);
        auto restarted = f.migration();
        NSDictionary* diagnostic = restarted->perform(@{@"action" : @"status"});
        assert(diagnostic[@"legacyRetirement"][@"login"] &&
               diagnostic[@"legacyRetirement"][@"setup"]);
        assert(removals == 2 && observations == 0);
        state = restarted->launchRetry();
        assert([state[@"state"] isEqual:@"idle"]);
        assert(![state[@"result"][@"code"] isEqual:@"legacy-items-remain"]);
        assert(removals == 2 && observations == 2);
        restarted->launchRetry();
        for (int i = 0; i < 5; ++i) {
            restarted->perform(@{@"action" : @"status"});
            restarted->observeResult(proof());
        }
        assert(removals == 2 && observations == 2 && f.requests == 1);
    }
    // A true failure on either item records BOTH outcomes and retains E2.
    for (bool failedSetup : {false, true}) {
        Fixture f;
        int calls = 0;
        f.op.retireLegacy = [&](bool setup, bool) {
            ++calls;
            return @{
                @"before" : @1,
                @"after" : @1,
                @"attempted" : @YES,
                @"ok" : @(setup != failedSetup),
                @"legacyItemsRemain" : @(setup != failedSetup),
                @"outcome" : setup == failedSetup ? @"failed" : @"legacy-items-remain"
            };
        };
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = proceed(*m);
        assert([state[@"state"] isEqual:@"retirement-pending"]);
        assert(fs::exists(f.op.pending) && calls == 2);
        assert(!fs::exists(f.root / "identity-account-retirement.plist"));
        assert(state[@"legacyRetirement"][@"login"] && state[@"legacyRetirement"][@"setup"]);
    }
    // Losing the TARGET registration during commit is never a legacy-only note.
    {
        Fixture f;
        auto helper = f.op.helper;
        f.op.helper = [&](NSDictionary* message) {
            NSDictionary* result = helper(message);
            if (![message[@"action"] isEqual:@"identity-status"]) {
                f.target = 0;
                f.afterRegister = 0;
            }
            return result;
        };
        auto m = f.migration();
        prepare(*m);
        NSDictionary* state = proceed(*m);
        assert([state[@"state"] isEqual:@"retirement-pending"]);
        assert([state[@"result"][@"code"] isEqual:@"target-login-unavailable"]);
        assert(fs::exists(f.op.pending) && f.legacyRemovals == 0);
        assert(!fs::exists(f.root / "identity-account-retirement.plist"));
    }
    for (NSString* code in @[ @"helper-failed", @"legacy-items-remain" ]) {
        Fixture f;
        f.helperResult = @{
            @"ok" : @NO,
            @"code" : code,
            @"accountCommitted" : @YES,
            @"legacyItemsRemain" : @YES,
            @"identityMachineMigrated" : @YES,
            @"targetIdentityVerified" : @YES
        };
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"outcome-unknown"]);
        assert(fs::exists(f.op.pending));
        assert(!fs::exists(f.root / "identity-account-retirement.plist"));
    }
}

void p8Regressions() {
    {
        // Restoration at the cap can be interrupted without creating an invalid
        // ordinal 3 that would quarantine the account record on the next launch.
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        NSDictionary* rolled = @{
            @"ok" : @NO,
            @"code" : @"legacy-reload-required",
            @"rollbackCompleted" : @YES,
            @"activationRequired" : @YES
        };
        f.helperResult = rolled;
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        f.helperResult = @{@"ok" : @YES};
        m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        f.helperResult = rolled;
        m->perform(
            @{@"action" : @"continue",
              @"allowActivation" : @YES,
              @"retryFailedAttempt" : @YES});
        f.crash = @"E5-replied";
        f.helperResult = @{@"ok" : @YES};
        try {
            m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        } catch (const Crash&) {
        }
        f.crash = nil;
        m = f.migration();
        NSDictionary* result = m->launchRetry();
        assert(!result[@"pendingFileNotice"] && fs::exists(f.op.pending));
        assert([result[@"failedAttempt"][@"attemptCount"] intValue] == 2);
    }
    for (bool restart : {false, true})
        for (bool recovery : {false, true}) {
            Fixture f;
            f.verified = false;
            auto m = f.migration();
            prepare(*m);
            if (recovery) {
                f.helperResult = @{
                    @"ok" : @NO,
                    @"code" : @"legacy-reload-required",
                    @"rollbackCompleted" : @YES,
                    @"activationRequired" : @YES
                };
                m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
            }
            f.helperResult = @{
                @"ok" : @NO,
                @"code" : @"audio-not-ready",
                @"restartRequired" : @(restart),
                @"legacyServicesRestored" : @YES,
                @"savedGraphPreserved" : @YES,
                @"audioDefaultsPreserved" : @NO,
                @"audioDefaultsRestorationCancelled" : @YES,
                @"notices" : @[ @"audio-default-restoration-cancelled" ]
            };
            NSDictionary* reply = m->perform(
                @{@"action" : recovery ? @"recover" : @"continue",
                  @"allowActivation" : @YES});
            assert([reply[@"state"] isEqual:@"audio-not-ready"]);
            assert([reply[@"audioRestoreRequired"] boolValue] == recovery);
            assert([reply[@"steps"][6][@"status"] isEqual:recovery ? @"waiting" : @"pending"]);
            assert([reply[@"failedAttempt"][@"attemptCount"] intValue] == 1);
            assert([reply[@"restorationAttempts"] intValue] == (recovery ? 1 : 0));
            assert(![reply[@"result"][@"rollbackCompleted"] boolValue]);
            const int before = f.requests;
            if (!restart && !recovery) {
                reply = m->perform(@{@"action" : @"continue", @"retryFailedAttempt" : @YES});
                assert([reply[@"state"] isEqual:@"audio-not-ready"]);
                assert([reply[@"failedAttempt"][@"attemptCount"] intValue] == 2);
            }
            const int capped = f.requests;
            reply = m->perform(@{
                @"action" : recovery ? @"recover" : @"continue",
                @"allowActivation" : @YES,
                @"retryFailedAttempt" : @YES
            });
            assert([reply[@"state"] isEqual:@"audio-not-ready"]);
            assert(f.requests == capped + ((!restart && recovery) ? 1 : 0));
            assert(capped == before + ((!restart && !recovery) ? 1 : 0));
            m = f.migration();
            reply = m->launchRetry();
            assert([reply[@"state"] isEqual:@"audio-not-ready"] && fs::exists(f.op.pending));
            {
                f.boot = @"test-boot-2";
                m = f.migration();
                reply = m->launchRetry();
                assert([reply[@"state"]
                    isEqual:recovery ? @"restore-check-required" : @"awaiting-choices"]);
                assert(!reply[@"failedAttempt"]);
                assert([reply[@"audioRestoreRequired"] boolValue] == recovery);
            }
        }
    // A proved new machine generation supersedes an older account activation failure.
    for (bool lostReply : {false, true}) {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"audio-update-rolled-back",
              @"rollbackCompleted" : @YES};
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        f.helperResult = @{
            @"ok" : @NO,
            @"code" : @"account-finish-required",
            @"identityMachineMigrated" : @YES,
            @"targetIdentityVerified" : @YES
        };
        if (lostReply)
            f.crash = @"E5-replied";
        try {
            m->perform(@{
                @"action" : @"continue",
                @"allowActivation" : @YES,
                @"retryFailedAttempt" : @YES
            });
        } catch (const Crash&) {
            assert(lostReply);
        }
        f.crash = nil;
        f.verified = true;
        m = f.migration();
        NSDictionary* reply = m->launchRetry();
        assert([reply[@"state"] isEqual:@"account-finish-required"]);
        assert(!reply[@"failedAttempt"] && fs::exists(f.op.pending));
    }
    // Unknown old-item errors get two actual attempts, then a durable final refusal.
    for (bool failedSetup : {false, true}) {
        Fixture f;
        int attempts = 0, observations = 0;
        f.op.retireLegacy = [&](bool setup, bool observeOnly) {
            if (setup == failedSetup)
                observeOnly ? ++observations : ++attempts;
            return @{
                @"before" : setup == failedSetup ? @1 : @0,
                @"after" : setup == failedSetup ? @1 : @0,
                @"attempted" : @(setup == failedSetup && !observeOnly),
                @"ok" : @(setup != failedSetup || observeOnly),
                @"legacyItemsRemain" : @(setup == failedSetup && observeOnly),
                @"outcome" : observeOnly ? @"observed"
                : setup == failedSetup   ? @"failed"
                                         : @"absent"
            };
        };
        auto m = f.migration();
        prepare(*m);
        assert([proceed(*m)[@"state"] isEqual:@"retirement-pending"] && attempts == 1);
        m = f.migration();
        assert([m->launchRetry()[@"state"] isEqual:@"legacy-items-remain"] && attempts == 2);
        assert(!fs::exists(f.op.pending));
        m = f.migration();
        m->launchRetry();
        assert(attempts == 2 && observations == 1);
    }
    // A machine-only launch has durable refusal memory even without E2.
    for (bool known : {false, true}) {
        Fixture f;
        int attempts = 0;
        f.op.retireLegacy = [&](bool setup, bool observeOnly) {
            assert(setup);
            if (!observeOnly)
                ++attempts;
            return @{
                @"before" : @2,
                @"after" : @2,
                @"attempted" : @(!observeOnly),
                @"ok" : @(known || observeOnly),
                @"legacyItemsRemain" : @(known || observeOnly),
                @"outcome" : observeOnly ? @"observed"
                : known                  ? @"legacy-items-remain"
                                         : @"failed"
            };
        };
        for (int launch = 0; launch < 4; ++launch) {
            auto m = f.migration();
            m->launchRetry();
        }
        assert(attempts == (known ? 1 : 2));
        assert(fs::exists(f.root / "identity-account-retirement.plist") &&
               !fs::exists(f.op.pending));
    }
    // Completion receipt safety: mode, uid, link attacks and size.
    for (int kind : {0, 1, 2, 3, 4}) {
        Fixture f;
        auto m = f.migration();
        prepare(*m);
        proceed(*m);
        const auto path = f.root / "identity-account-retirement.plist";
        if (kind == 0)
            chmod(path.c_str(), 0644);
        if (kind == 1) {
            NSMutableDictionary* value =
                [[NSDictionary dictionaryWithContentsOfFile:@(path.c_str())] mutableCopy];
            value[@"uid"] = @(getuid() + 1);
            [value writeToFile:@(path.c_str()) atomically:YES];
            chmod(path.c_str(), 0600);
        }
        if (kind == 2) {
            fs::rename(path, f.root / "real");
            fs::create_symlink(f.root / "real", path);
        }
        if (kind == 3)
            fs::create_hard_link(path, f.root / "hardlink");
        if (kind == 4) {
            std::string oversized(65537, 'x');
            std::ofstream file(path);
            file << oversized;
        }
        m = f.migration();
        NSDictionary* reply = m->perform(@{@"action" : @"status"});
        assert(reply[@"legacyRetirementReceiptError"]);
        assert([reply[@"state"] isEqual:@"idle"]);
    }
}

void p9Regressions() {
    auto slow = [] {
        return @{
            @"ok" : @NO,
            @"code" : @"audio-not-ready",
            @"restartRequired" : @NO,
            @"savedGraphPreserved" : @YES,
            @"audioDefaultsPreserved" : @NO
        };
    };
    auto rolled = [] {
        return @{
            @"ok" : @NO,
            @"code" : @"legacy-reload-required",
            @"rollbackCompleted" : @YES,
            @"activationRequired" : @YES
        };
    };
    // Full migration -> rollback -> repeated slow repair -> boot -> repair -> success.
    {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.helperResult = rolled();
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        for (int attempt = 1; attempt <= 4; ++attempt) {
            f.helperResult = slow();
            NSDictionary* value = m->perform(@{@"action" : @"recover"});
            assert([f.sent[@"action"] isEqual:@"repair"]);
            assert(![f.sent[@"allowActivation"] boolValue]);
            assert([value[@"audioRestoreRequired"] boolValue]);
            assert([value[@"failedAttempt"][@"attemptCount"] intValue] == 1);
            assert([value[@"restorationAttempts"] intValue] == attempt);
        }
        m = f.migration();
        NSDictionary* relaunched = m->launchRetry();
        assert([relaunched[@"audioRestoreRequired"] boolValue]);
        assert([relaunched[@"steps"][0][@"status"] isEqual:@"done"]);
        assert([relaunched[@"steps"][6][@"status"] isEqual:@"waiting"]);
        f.boot = @"test-boot-2";
        m = f.migration();
        assert([m->launchRetry()[@"state"] isEqual:@"restore-check-required"]);
        // A prepared phase must still route Continue to repair, never migrate.
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"activation-required",
              @"activationRequired" : @YES};
        NSDictionary* value = m->perform(@{@"action" : @"continue"});
        assert([f.sent[@"action"] isEqual:@"repair"]);
        assert([value[@"pendingPhase"] isEqual:@"prepared"] &&
               [value[@"audioRestoreRequired"] boolValue]);
        assert([m->perform(@{@"action" : @"cancel"})[@"code"] isEqual:@"recovery-required"]);
        assert(fs::exists(f.op.pending));
        f.helperResult = @{@"ok" : @YES, @"legacyReloadCompleted" : @YES};
        value = m->perform(@{@"action" : @"recover"});
        assert([f.sent[@"action"] isEqual:@"repair"]);
        assert(![value[@"audioRestoreRequired"] boolValue]);
        assert([value[@"steps"][6][@"status"] isEqual:@"done"]);
        NSDictionary* disk = [NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())];
        assert(!disk[@"audioRestoreRequired"]);
    }
    // A migration cap never limits repair, whatever reply happened to be last.
    for (bool lastSlow : {false, true}) {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.helperResult = rolled();
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        if (lastSlow) {
            f.helperResult = slow();
            m->perform(@{@"action" : @"recover"});
        }
        for (int i = 0; i < 4; ++i) {
            f.helperResult = lastSlow ? slow() : rolled();
            m->perform(@{@"action" : @"recover"});
        }
        assert(f.requests >= 5 && [f.sent[@"action"] isEqual:@"repair"]);
    }
    // Repair remains available even when BOTH migration slots were consumed.
    for (bool slowLast : {false, true}) {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.helperResult = rolled();
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        NSMutableDictionary* disk =
            [[NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())] mutableCopy];
        NSMutableDictionary* failure = [disk[@"failedAttempt"] mutableCopy];
        failure[@"attemptCount"] = @2;
        disk[@"failedAttempt"] = failure;
        assert([disk writeToFile:@(f.op.pending.c_str()) atomically:YES]);
        m = f.migration();
        m->launchRetry();
        f.helperResult = slowLast ? slow() : rolled();
        for (int i = 1; i <= 3; ++i) {
            const int before = f.requests;
            NSDictionary* value = m->perform(@{@"action" : @"recover"});
            assert(f.requests == before + 1 && [f.sent[@"action"] isEqual:@"repair"]);
            assert([value[@"failedAttempt"][@"attemptCount"] intValue] == 2);
            assert([value[@"restorationAttempts"] intValue] == i);
        }
    }
    // Exhausted helper replies can use a legacy code with restartRequired.
    {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"audio-retry-exhausted",
              @"restartRequired" : @YES};
        NSDictionary* value = m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        assert([value[@"state"] isEqual:@"audio-not-ready"]);
        assert([value[@"result"][@"originalCode"] isEqual:@"audio-retry-exhausted"]);
    }
    // Missing recorded UUID and a failing native sysctl adapter each allow one
    // explicit no-reload check per launch, never an unconfirmed dispatch.
    for (int mode : {0, 1, 2}) {
        Fixture f;
        f.verified = false;
        if (mode == 0)
            f.boot = @"";
        if (mode == 1) {
            f.op.bootSession = {};
            f.op.bootSessionRead = [](char*, size_t*) {
                return -1;
            };
        }
        auto m = f.migration();
        prepare(*m);
        f.helperResult = @{@"ok" : @NO, @"code" : @"audio-not-ready", @"restartRequired" : @YES};
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        if (mode == 2)
            f.boot = @""; // recorded UUID known, current UUID unavailable
        NSDictionary* value = m->perform(@{@"action" : @"continue"});
        assert([value[@"restartCheckAvailable"] boolValue]);
        const int before = f.requests;
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        assert(f.requests == before);
        value = m->perform(@{@"action" : @"continue", @"retryFailedAttempt" : @YES});
        assert(f.requests == before + 1 && ![value[@"restartCheckAvailable"] boolValue]);
        assert(![f.sent[@"allowActivation"] boolValue]);
        m->perform(@{@"action" : @"continue", @"retryFailedAttempt" : @YES});
        assert(f.requests == before + 1);
        m = f.migration();
        value = m->launchRetry();
        assert([value[@"restartCheckAvailable"] boolValue]);
        f.helperResult = slow();
        value = m->perform(@{@"action" : @"continue", @"retryFailedAttempt" : @YES});
        assert([value[@"state"] isEqual:@"audio-not-ready"] &&
               ![value[@"result"][@"restartRequired"] boolValue]);
    }
    // Current machine proof clears actual debt and boot metadata, not just an
    // otherwise empty failed-attempt fixture.
    {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.helperResult = rolled();
        m->perform(@{@"action" : @"continue", @"allowActivation" : @YES});
        f.helperResult = slow();
        m->perform(@{@"action" : @"recover"});
        NSDictionary* before = [NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())];
        assert([before[@"audioRestoreRequired"] boolValue] && before[@"restartBootSession"]);
        f.verified = true;
        m = f.migration();
        NSDictionary* value = m->launchRetry();
        NSDictionary* after = [NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())];
        assert(![value[@"audioRestoreRequired"] boolValue]);
        assert(!after[@"audioRestoreRequired"] && !after[@"restartBootSession"]);
    }
    // A standalone repair has no failed migration marker. Machine proof must
    // still supersede its old audio result as well as clearing restoration debt.
    {
        Fixture f;
        f.verified = false;
        f.helperResult = slow();
        auto m = f.migration();
        NSDictionary* value = m->perform(@{@"action" : @"recover"});
        assert([value[@"audioRestoreRequired"] boolValue] && !value[@"failedAttempt"]);
        f.verified = true;
        m = f.migration();
        value = m->launchRetry();
        assert([value[@"state"] isEqual:@"account-finish-required"]);
        assert(![value[@"audioRestoreRequired"] boolValue]);
        assert(![value[@"result"][@"code"] isEqual:@"audio-not-ready"]);
    }
    // A clean fresh install has nothing to record, including no support folder.
    {
        Fixture f;
        f.op.pending = f.root / "missing" / "identity-account-pending.plist";
        f.op.retireLegacy = [](bool, bool) {
            return @{
                @"before" : @0,
                @"after" : @0,
                @"attempted" : @NO,
                @"ok" : @YES,
                @"legacyItemsRemain" : @NO,
                @"outcome" : @"absent"
            };
        };
        auto m = f.migration();
        NSDictionary* value = m->launchRetry();
        assert([value[@"state"] isEqual:@"idle"]);
        assert(!fs::exists(f.op.pending.parent_path()));
        assert(!value[@"legacyRetirementReceiptError"]);
    }
    // No-pending shared setup cleanup creates a private support directory only
    // when a real attempt needs a receipt. An interrupted call is bounded too.
    {
        Fixture f;
        f.op.pending = f.root / "new-support" / "identity-account-pending.plist";
        int attempts = 0;
        f.op.retireLegacyWithIntent = [&](bool setup, bool observe,
                                          const std::function<void(int)>& intent) -> NSDictionary* {
            assert(setup);
            if (!observe) {
                intent(1);
                ++attempts;
                throw Crash{};
            }
            return @{
                @"before" : @1,
                @"after" : @1,
                @"attempted" : @NO,
                @"ok" : @YES,
                @"legacyItemsRemain" : @YES,
                @"outcome" : @"observed"
            };
        };
        for (int launch = 1; launch <= 2; ++launch) {
            auto m = f.migration();
            try {
                m->launchRetry();
                assert(false);
            } catch (const Crash&) {
            }
            struct stat info{};
            assert(!lstat(f.op.pending.parent_path().c_str(), &info));
            assert((info.st_mode & 0777) == 0700);
            const auto receipt = f.op.pending.parent_path() / "identity-account-retirement.plist";
            NSDictionary* disk = [NSDictionary dictionaryWithContentsOfFile:@(receipt.c_str())];
            assert([disk[@"legacyRetirement"][@"setup"][@"attemptCount"] intValue] == launch);
        }
        auto m = f.migration();
        NSDictionary* value = m->launchRetry();
        assert([value[@"state"] isEqual:@"legacy-items-remain"] && attempts == 2);
    }
    // Crashing inside each old-item unregister still consumes its durable slot.
    for (bool failingSetup : {false, true}) {
        Fixture f;
        int attempts = 0, observations = 0;
        f.op.retireLegacyWithIntent = [&](bool setup, bool observe,
                                          const std::function<void(int)>& intent) -> NSDictionary* {
            if (setup != failingSetup)
                return @{
                    @"before" : @0,
                    @"after" : @0,
                    @"attempted" : @NO,
                    @"ok" : @YES,
                    @"legacyItemsRemain" : @NO,
                    @"outcome" : @"absent"
                };
            if (!observe) {
                intent(1);
                ++attempts;
                throw Crash{};
            }
            ++observations;
            return @{
                @"before" : @1,
                @"after" : @1,
                @"attempted" : @NO,
                @"ok" : @YES,
                @"legacyItemsRemain" : @YES,
                @"outcome" : @"observed"
            };
        };
        auto m = f.migration();
        prepare(*m);
        try {
            proceed(*m);
            assert(false);
        } catch (const Crash&) {
        }
        auto read = [&] {
            return [NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())];
        };
        NSString* key = failingSetup ? @"setup" : @"login";
        assert([read()[@"legacyRetirement"][key][@"attemptCount"] intValue] == 1);
        m = f.migration();
        try {
            m->launchRetry();
            assert(false);
        } catch (const Crash&) {
        }
        assert([read()[@"legacyRetirement"][key][@"attemptCount"] intValue] == 2);
        m = f.migration();
        NSDictionary* value = m->launchRetry();
        assert([value[@"state"] isEqual:@"legacy-items-remain"]);
        assert(attempts == 2 && observations == 1 && !fs::exists(f.op.pending));
    }
}

void p11Regressions() {
    // A read-only proof check must not retire or re-run a committed account.
    {
        Fixture f;
        f.helperRetireFails = true;
        auto m = f.migration();
        prepare(*m);
        proceed(*m);
        const int helper = f.helperRemovals, login = f.legacyRemovals;
        f.helperRetireFails = false;
        NSDictionary* value = m->perform(@{@"action" : @"status", @"checkHelper" : @YES});
        assert([value[@"pendingPhase"] isEqual:@"committed"] && fs::exists(f.op.pending));
        assert(f.helperRemovals == helper && f.legacyRemovals == login);
        value = m->perform(@{@"action" : @"continue"});
        assert([value[@"state"] isEqual:@"complete"] && !fs::exists(f.op.pending));
    }
    for (NSString* code in @[
             @"maintenance-timeout", @"maintenance-interrupted", @"helper-unavailable",
             @"audio-maintenance-busy", @"busy", @"incomplete-app", @"app-registration-failed",
             @"audio-maintenance-failed"
         ]) {
        Fixture f;
        f.verified = false;
        bool busyCheck = false;
        int checks = 0;
        IdentityEditorMigration* active = nullptr;
        auto original = f.op.helper;
        f.op.helper = [&](NSDictionary* request) -> NSDictionary* {
            if ([request[@"action"] isEqual:@"identity-status"]) {
                ++checks;
                assert(active && [active->snapshot()[@"busy"] isEqual:@YES]);
                assert([active->snapshot()[@"progress"][@"phase"] isEqual:@"checking-update"]);
                assert(request.count == 2 && !request[@"allowActivation"]);
                return busyCheck
                           ? @{@"ok" : @NO,
                               @"code" : @"audio-maintenance-busy"}
                           : proof(false);
            }
            return original(request);
        };
        auto m = f.migration();
        active = m.get();
        prepare(*m);
        f.helperResult = @{@"ok" : @NO, @"code" : code};
        NSDictionary* value = proceed(*m);
        assert([value[@"state"] isEqual:@"outcome-unknown"] &&
               [value[@"outcomeUnknown"] boolValue]);
        const int before = f.requests;
        value = m->perform(@{@"action" : @"status", @"checkHelper" : @YES});
        assert(checks == 1 && f.requests == before && [value[@"recoveryCheckedIdle"] boolValue]);
        value = m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        assert([f.sent[@"action"] isEqual:@"repair"] && [f.sent[@"allowActivation"] isEqual:@YES]);
        assert([value[@"state"] isEqual:@"outcome-unknown"] &&
               [value[@"pendingPhase"] isEqual:@"requesting"]);
        assert([value[@"audioRestoreRequired"] boolValue] &&
               ![value[@"recoveryCheckedIdle"] boolValue]);
        NSDictionary* disk = [NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())];
        assert([disk[@"phase"] isEqual:@"requesting"] && [disk[@"audioRestoreRequired"] boolValue]);
        busyCheck = true;
        value = m->perform(@{@"action" : @"status", @"checkHelper" : @YES});
        assert(checks == 2 && f.requests == before + 1 &&
               ![value[@"recoveryCheckedIdle"] boolValue]);
        assert([value[@"state"] isEqual:@"outcome-unknown"]);
        busyCheck = false;
        m->perform(@{@"action" : @"status", @"checkHelper" : @YES});
        f.helperResult = @{@"ok" : @NO, @"code" : @"maintenance-timeout"};
        value = m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        assert([value[@"outcomeUnknown"] boolValue] &&
               [value[@"pendingPhase"] isEqual:@"requesting"]);
        assert([f.sent[@"allowActivation"] isEqual:@YES]);
    }
    // A crash-normalised B is explicitly interrupted, never fresh proof.
    {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        NSMutableDictionary* record =
            [[NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())] mutableCopy];
        record[@"phase"] = @"requesting";
        record[@"lastResult"] =
            @{@"ok" : @NO,
              @"code" : @"audio-not-ready",
              @"audioDefaultsPreserved" : @YES};
        [record writeToFile:@(f.op.pending.c_str()) atomically:YES];
        chmod(f.op.pending.c_str(), 0600);
        m = f.migration();
        NSDictionary* value = m->launchRetry();
        assert([value[@"interrupted"] boolValue]);
        record = [[NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())] mutableCopy];
        assert([record[@"interrupted"] boolValue]);
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"audio-not-ready",
              @"audioDefaultsPreserved" : @YES};
        value = m->perform(@{@"action" : @"continue", @"retryFailedAttempt" : @YES});
        assert(![value[@"interrupted"] boolValue] && [f.sent[@"allowActivation"] isEqual:@NO]);
    }
    // Explicit never-dispatched intent must not be charged by a rollback reply.
    {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        NSMutableDictionary* record =
            [[NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())] mutableCopy];
        record[@"phase"] = @"requesting";
        record[@"activationIntent"] = @{@"attemptCount" : @1, @"dispatched" : @NO};
        [record writeToFile:@(f.op.pending.c_str()) atomically:YES];
        chmod(f.op.pending.c_str(), 0600);
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"audio-update-rolled-back",
              @"rollbackCompleted" : @YES};
        m = f.migration();
        m->launchRetry();
        NSDictionary* value = m->perform(@{@"action" : @"recover"});
        assert(!value[@"failedAttempt"]);
    }
    // A status repaint does not save, even when the journal parent is unusable.
    {
        Fixture f;
        auto m = f.migration();
        prepare(*m);
        const auto saved = f.root.string() + "-saved";
        fs::rename(f.root, saved);
        {
            std::ofstream blocked(f.root);
            blocked << "not a directory";
        }
        f.target = 0;
        NSDictionary* value = m->perform(@{@"action" : @"status"});
        assert([value[@"loginObserved"] isEqual:@"not-registered"]);
        // Explicit read-only checks may persist a new observation, but an I/O
        // failure must return the prior view rather than leave busy stuck on.
        NSDictionary* checked = m->perform(@{@"action" : @"status", @"checkHelper" : @YES});
        assert(![checked[@"busy"] boolValue]);
        assert([checked[@"state"] isEqual:value[@"state"]]);
        fs::remove(f.root);
        fs::rename(saved, f.root);
        assert([value[@"loginObserved"] isEqual:@"not-registered"]);
    }
    // Automatic status must never throw, including adapter/read failures.
    {
        Fixture f;
        int logs = 0;
        f.op.log = [&](const std::string&) {
            ++logs;
        };
        auto m = f.migration();
        prepare(*m);
        f.op.loginStatus = [](bool) -> int {
            throw std::runtime_error("status unavailable");
        };
        // The migration owns a copied adapter, so create it after replacement.
        m = f.migration();
        m->launchRetry();
        m->perform(@{@"action" : @"status"});
        assert(logs > 0);
    }
}
void p10Regressions() {
    // Committed defaults evidence survives a later retirement exception/relaunch.
    {
        Fixture f;
        NSMutableDictionary* result = [helperReply(@"migrate-success") mutableCopy];
        result[@"audioDefaultsPreserved"] = @NO;
        result[@"audioDefaultsRestorationCancelled"] = @YES;
        f.helperResult = result;
        f.helperRetireFails = true;
        auto m = f.migration();
        prepare(*m);
        proceed(*m);
        m = f.migration();
        NSDictionary* value = m->launchRetry();
        assert([value[@"state"] isEqual:@"retirement-pending"]);
        assert([value[@"committedResult"][@"audioDefaultsPreserved"] isEqual:@NO]);
        f.helperRetireFails = false;
        value = m->launchRetry();
        assert([value[@"state"] isEqual:@"complete"] &&
               [value[@"result"][@"audioDefaultsPreserved"] isEqual:@NO]);
    }
    // Interrupted no-reload attempts retain the charged failure count, not an
    // uncharged stale intent; all F values and both unknown-boot forms load.
    for (bool restart : {false, true})
        for (int failed : {0, 1, 2}) {
            Fixture f;
            f.verified = false;
            f.boot = restart ? @"" : @"test-boot-1";
            NSMutableDictionary* record = [@{
                @"version" : @1,
                @"uid" : @(getuid()),
                @"targetBefore" : @1,
                @"registeredTarget" : @NO,
                @"loginChoice" : @"on",
                @"accountFinish" : @NO,
                @"phase" : @"requesting",
                @"activationIntent" : @{@"attemptCount" : @2, @"dispatched" : @YES},
                @"restartBootSession" : f.boot,
                @"lastResult" :
                    @{@"ok" : @NO, @"code" : @"audio-not-ready", @"restartRequired" : @(restart)}
            } mutableCopy];
            if (failed)
                record[@"failedAttempt"] = @{
                    @"version" : @1,
                    @"cause" : @"validation",
                    @"lastStep" : @"identity-user-started",
                    @"attemptCount" : @(failed),
                    @"failedAt" : @1
                };
            assert([record writeToFile:@(f.op.pending.c_str()) atomically:YES]);
            chmod(f.op.pending.c_str(), 0600);
            auto m = f.migration();
            NSDictionary* value = m->launchRetry();
            assert([value[@"pendingPhase"] isEqual:@"prepared"]);
            NSDictionary* disk =
                [NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())];
            assert(!disk[@"activationIntent"] &&
                   [disk[@"failedAttempt"][@"attemptCount"] intValue] == failed);
            f.helperResult =
                @{@"ok" : @NO,
                  @"code" : @"audio-not-ready",
                  @"restartRequired" : @(restart)};
            if (!restart && failed == 2) {
                assert([m->perform(@{@"action" : @"cancel"})[@"state"] isEqual:@"cancelled"]);
            } else {
                m->perform(@{@"action" : @"continue", @"retryFailedAttempt" : @YES});
                assert(f.requests == 1);
                assert([f.sent[@"action"] isEqual:@"migrate"] &&
                       [f.sent[@"allowActivation"] isEqual:@NO]);
                if (restart) {
                    assert(![m->snapshot()[@"restartCheckAvailable"] boolValue]);
                    m->perform(@{@"action" : @"continue", @"retryFailedAttempt" : @YES});
                    assert(f.requests == 1);
                }
            }
        }
    // A crash before entering dispatch is not an activated/failed attempt.
    {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.crash = @"E5-intent";
        try {
            proceed(*m);
            assert(false);
        } catch (const Crash&) {
        }
        assert(f.requests == 0);
        NSDictionary* disk = [NSDictionary dictionaryWithContentsOfFile:@(f.op.pending.c_str())];
        assert([disk[@"activationIntent"][@"dispatched"] isEqual:@NO]);
        f.crash = nil;
        f.helperResult = @{@"ok" : @YES};
        m = f.migration();
        m->launchRetry();
        NSDictionary* value = m->perform(@{@"action" : @"recover"});
        assert(!value[@"failedAttempt"] && f.requests == 1);
    }
    for (NSString* code in
         @[ @"maintenance-timeout", @"maintenance-interrupted", @"helper-unavailable" ]) {
        Fixture f;
        f.verified = false;
        auto m = f.migration();
        prepare(*m);
        f.helperResult =
            @{@"ok" : @NO,
              @"code" : @"audio-update-rolled-back",
              @"rollbackCompleted" : @YES};
        proceed(*m);
        f.helperResult = @{@"ok" : @NO, @"code" : code};
        NSDictionary* value = m->perform(
            @{@"action" : @"continue",
              @"allowActivation" : @YES,
              @"retryFailedAttempt" : @YES});
        assert([value[@"outcomeUnknown"] isEqual:@YES] &&
               [value[@"state"] isEqual:@"outcome-unknown"]);
        f.helperResult = @{@"ok" : @YES};
        value = m->perform(@{@"action" : @"recover", @"allowActivation" : @YES});
        assert([f.sent[@"action"] isEqual:@"repair"] && ![value[@"outcomeUnknown"] boolValue]);
        assert([f.sent[@"allowActivation"] isEqual:@YES]);
    }
    // No permission-changing syscalls: wrong ownership is injected at fstat.
    for (int unsafe : {0, 1, 2}) {
        Fixture f;
        const auto folder = f.root / "support";
        fs::create_directory(folder);
        if (unsafe == 0) {
            const auto alias = f.root / "alias";
            fs::create_directory_symlink(folder, alias);
            f.op.pending = alias / "pending.plist";
        } else
            f.op.pending = folder / "pending.plist";
        if (unsafe == 1)
            chmod(folder.c_str(), 0777);
        if (unsafe == 2)
            f.op.directoryStat = [](int fd, struct stat* info) {
                const int result = fstat(fd, info);
                info->st_uid = getuid() + 1;
                return result;
            };
        int calls = 0;
        f.op.retireLegacyWithIntent = [&](bool, bool,
                                          const std::function<void(int)>& intent) -> NSDictionary* {
            intent(1);
            ++calls;
            return @{
                @"before" : @1,
                @"after" : @1,
                @"attempted" : @YES,
                @"ok" : @YES,
                @"legacyItemsRemain" : @YES,
                @"outcome" : @"legacy-items-remain"
            };
        };
        auto m = f.migration();
        NSDictionary* value = m->launchRetry();
        assert([value[@"state"] isEqual:@"retirement-pending"] && calls == 0);
        assert(!fs::exists(folder / "identity-account-retirement.plist"));
    }
    // A failed pre-call persistence must not consume a real unregister slot.
    {
        Fixture f;
        int metadata = 0, calls = 0;
        f.op.directoryStat = [&](int fd, struct stat* info) {
            return metadata++ == 0 ? -1 : fstat(fd, info);
        };
        f.op.retireLegacyWithIntent = [&](bool setup, bool observe,
                                          const std::function<void(int)>& intent) -> NSDictionary* {
            if (!setup)
                return @{
                    @"before" : @0,
                    @"after" : @0,
                    @"attempted" : @NO,
                    @"ok" : @YES,
                    @"legacyItemsRemain" : @NO,
                    @"outcome" : @"absent"
                };
            if (!observe) {
                intent(1);
                ++calls;
            }
            return @{
                @"before" : @1,
                @"after" : @1,
                @"attempted" : @(!observe),
                @"ok" : @(observe),
                @"legacyItemsRemain" : @(observe),
                @"outcome" : observe ? @"observed" : @"failed"
            };
        };
        auto m = f.migration();
        m->launchRetry();
        const auto receipt = f.root / "identity-account-retirement.plist";
        NSDictionary* disk = [NSDictionary dictionaryWithContentsOfFile:@(receipt.c_str())];
        assert(calls == 0 && [disk[@"legacyRetirement"][@"setup"][@"attemptCount"] intValue] == 0);
        m = f.migration();
        m->launchRetry();
        disk = [NSDictionary dictionaryWithContentsOfFile:@(receipt.c_str())];
        assert(calls == 1 && [disk[@"legacyRetirement"][@"setup"][@"attemptCount"] intValue] == 1);
        m = f.migration();
        NSDictionary* value = m->launchRetry();
        assert(calls == 2 && [value[@"state"] isEqual:@"legacy-items-remain"] &&
               [value[@"result"][@"sharedSetup"] boolValue]);
        m = f.migration();
        value = m->launchRetry();
        assert(calls == 2 && [value[@"state"] isEqual:@"idle"]);
        // A second account still has to finish. Its shared refusal is carried
        // into admission, without retrying or announcing it a second time.
        value = prepare(*m, @"on", true);
        assert([value[@"state"] isEqual:@"awaiting-choices"]);
        value = proceed(*m);
        assert([value[@"state"] isEqual:@"complete"] && calls == 2);
        assert([value[@"result"][@"legacyItemsRemain"] isEqual:@YES]);
    }
}
int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc == 2 && std::string_view(argv[1]) == "--bridge-fixture")
            return fixtureRunner();
        assert(argc == 1);
        p11Regressions();
        p10Regressions();
        p9Regressions();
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
#if defined(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
        diagnosticResume();
#endif
        p6SeamRegressions();
        p7RetirementRegressions();
        p8Regressions();
        std::puts("PASS: editor E1-E7, all Login Item statuses, per-kind consent, final helper "
                  "states, rollback and launch recovery");
    }
}
