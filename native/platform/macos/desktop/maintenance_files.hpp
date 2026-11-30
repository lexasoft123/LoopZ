#pragma once

#include <filesystem>
#include <string>
#include <functional>
#include <vector>
#include <sys/types.h>

namespace loopz::macos {
struct AudioInstallEntry {
    // An empty source retires the target only after verification, via retire().
    std::filesystem::path source, target;
    // Optional caller-owned directory descriptor for publishing into a user home.
    int targetDirectory{-1};
    // Only fixed-plan user files: retain a concurrent edit beside the file
    // before restoring the old snapshot. Immutable components never use this.
    bool preserveModifiedOnRollback{false};
};
// Only the privileged helper supplies production paths. Journals contain entry
// indices and digests, never caller-selected destinations or commands.
class AudioInstallTransaction {
  public:
    AudioInstallTransaction(std::filesystem::path directory, std::vector<AudioInstallEntry> entries,
                            std::function<void(const char*, size_t)> checkpoint = {});
    void prepare(const std::function<void(const std::filesystem::path&)>& verifyStage = {});
    void promote();
    void retire();
    void rollback();
    void commit();
    // Only committed recovery may exempt caller-identified mutable user files.
    // Rollback and the commit decision always verify every entry. committedVerified
    // runs after the committed hash checks and before the journal is removed.
    bool recover(const std::function<bool(size_t)>& verifyCommitted = {},
                 const std::function<void()>& committedVerified = {});
    const std::filesystem::path& workspace() const noexcept;
    const std::vector<std::filesystem::path>& preservedEdits() const noexcept;

  private:
    std::filesystem::path directory_, work_;
    std::vector<AudioInstallEntry> entries_;
    std::vector<std::string> oldHashes_, newHashes_;
    std::vector<std::filesystem::path> preservedEdits_;
    size_t attempted_{0};
    std::function<void(const char*, size_t)> checkpoint_;
    void save(const char* phase);
    void clean();
    void moveFromTarget(size_t index, const std::filesystem::path& backup);
    void moveToTarget(const std::filesystem::path& source, size_t index);
    void removeTarget(size_t index);
};
std::string audioTreeDigest(const std::filesystem::path& path);
void protectAudioTree(const std::filesystem::path& path, uid_t owner, gid_t group);
void syncAudioTree(const std::filesystem::path& path);
} // namespace loopz::macos
