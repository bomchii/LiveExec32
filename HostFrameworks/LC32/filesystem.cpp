#include <array>
#include <cstring>
#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>
#include "dynarmic.h"
#include "dynarmic_internal.h"
#include "darwin_file_syscalls.h"
#include "filesystem.h"

extern "C" const char *LC32LegacyFontFolderHostPath(void);

using namespace std;

namespace {

bool NormalizeGuestAbsolutePath(const char *input, char output[PATH_MAX]) {
    if(input == nullptr || output == nullptr) {
        errno = EFAULT;
        return false;
    }
    if(input[0] != '/') {
        errno = EINVAL;
        return false;
    }

    size_t inputLength = 0;
    while(inputLength < PATH_MAX && input[inputLength] != '\0') {
        ++inputLength;
    }
    if(inputLength == PATH_MAX) {
        errno = ENAMETOOLONG;
        return false;
    }

    size_t terminalEnd = inputLength;
    while(terminalEnd > 1 && input[terminalEnd - 1] == '/') {
        --terminalEnd;
    }
    size_t terminalStart = terminalEnd;
    while(terminalStart > 0 && input[terminalStart - 1] != '/') {
        --terminalStart;
    }
    const size_t terminalLength = terminalEnd - terminalStart;
    const bool preserveTerminalDirectoryComponent =
        (terminalLength == 1 && input[terminalStart] == '.') ||
        (terminalLength == 2 && input[terminalStart] == '.' &&
            input[terminalStart + 1] == '.');

    /* Store the output length before each retained component. Popping that
     * length for `..` clamps traversal at the guest root without ever
     * constructing a host path outside the selected mount. */
    std::array<size_t, PATH_MAX / 2 + 1> componentRewind{};
    size_t componentCount = 0;
    size_t outputLength = 1;
    output[0] = '/';

    size_t cursor = 0;
    while(cursor < inputLength) {
        while(cursor < inputLength && input[cursor] == '/') {
            ++cursor;
        }
        const size_t componentStart = cursor;
        while(cursor < inputLength && input[cursor] != '/') {
            ++cursor;
        }
        const size_t componentLength = cursor - componentStart;
        if(componentLength == 0 ||
                (componentLength == 1 && input[componentStart] == '.')) {
            continue;
        }
        if(componentLength == 2 && input[componentStart] == '.' &&
                input[componentStart + 1] == '.') {
            if(componentCount != 0) {
                outputLength = componentRewind[--componentCount];
            }
            continue;
        }

        const size_t separatorLength = outputLength == 1 ? 0 : 1;
        if(componentLength >=
                PATH_MAX - outputLength - separatorLength) {
            errno = ENAMETOOLONG;
            return false;
        }
        componentRewind[componentCount++] = outputLength;
        if(separatorLength != 0) {
            output[outputLength++] = '/';
        }
        memcpy(output + outputLength, input + componentStart,
            componentLength);
        outputLength += componentLength;
    }

    if(preserveTerminalDirectoryComponent) {
        const size_t suffixLength = outputLength == 1 ? 1 : 2;
        if(outputLength + suffixLength >= PATH_MAX) {
            errno = ENAMETOOLONG;
            return false;
        }
        if(outputLength != 1) {
            output[outputLength++] = '/';
        }
        output[outputLength++] = '.';
    } else if(inputLength > 1 && input[inputLength - 1] == '/' &&
            outputLength > 1) {
        if(outputLength + 1 >= PATH_MAX) {
            errno = ENAMETOOLONG;
            return false;
        }
        output[outputLength++] = '/';
    }
    output[outputLength] = '\0';
    return true;
}

bool IsSafeCaseInsensitiveRoot(const std::string &root) {
    if(root.empty() || root == "/" || root == "/dev" || root == "/System" ||
            root == "/var" || root == "/private/var") {
        return false;
    }
    if(root.rfind("/dev/", 0) == 0 || root.rfind("/System/", 0) == 0) {
        return false;
    }
    return true;
}

std::string ResolveCaseInsensitiveHostPath(
        const std::string &hostPath, const std::string &allowedRoot) {
    if(hostPath.empty() || !IsSafeCaseInsensitiveRoot(allowedRoot)) {
        return hostPath;
    }

    std::string root = allowedRoot;
    while(root.size() > 1 && root.back() == '/') {
        root.pop_back();
    }
    if(hostPath.size() <= root.size() ||
            hostPath.compare(0, root.size(), root) != 0 ||
            hostPath[root.size()] != '/') {
        return hostPath;
    }

    const int savedErrno = errno;
    struct stat st = {};
    if(lstat(hostPath.c_str(), &st) == 0 || errno != ENOENT) {
        errno = savedErrno;
        return hostPath;
    }

    if(lstat(root.c_str(), &st) != 0) {
        errno = savedErrno;
        return hostPath;
    }

    const bool trailingSlash = hostPath.back() == '/';
    std::string remainder = hostPath.substr(root.size() + 1);
    std::vector<std::string> components;
    size_t cursor = 0;
    while(cursor < remainder.size()) {
        while(cursor < remainder.size() && remainder[cursor] == '/') {
            ++cursor;
        }
        const size_t start = cursor;
        while(cursor < remainder.size() && remainder[cursor] != '/') {
            ++cursor;
        }
        if(cursor > start) {
            components.emplace_back(remainder, start, cursor - start);
        }
    }
    if(components.empty()) {
        errno = savedErrno;
        return hostPath;
    }

    std::string current = root;
    bool changedAnyComponent = false;
    for(size_t i = 0; i < components.size(); ++i) {
        const std::string &component = components[i];
        std::string exactCandidate = current + "/" + component;
        if(lstat(exactCandidate.c_str(), &st) == 0) {
            current = std::move(exactCandidate);
            continue;
        }
        if(errno != ENOENT) {
            errno = savedErrno;
            return hostPath;
        }

        DIR *dir = opendir(current.c_str());
        if(dir == nullptr) {
            for(size_t j = i; j < components.size(); ++j) {
                current += "/";
                current += components[j];
            }
            break;
        }

        std::string matchedName;
        while(struct dirent *entry = readdir(dir)) {
            if(strcmp(entry->d_name, ".") == 0 ||
                    strcmp(entry->d_name, "..") == 0) {
                continue;
            }
            if(strcasecmp(entry->d_name, component.c_str()) == 0) {
                matchedName = entry->d_name;
                break;
            }
        }
        closedir(dir);

        if(!matchedName.empty()) {
            current += "/";
            current += matchedName;
            changedAnyComponent = true;
            continue;
        }

        // Preserve non-existent trailing components so O_CREAT creates inside
        // the case-matched parent directory.
        for(size_t j = i; j < components.size(); ++j) {
            current += "/";
            current += components[j];
        }
        break;
    }

    if(trailingSlash && !current.empty() && current.back() != '/') {
        current += "/";
    }
    errno = savedErrno;
    if(!changedAnyComponent || current.size() >= PATH_MAX) {
        return hostPath;
    }
    return current;
}

std::string TryGameloftSoundArchiveFallback(
        const std::string &hostPath, const std::string &allowedRoot) {
    if(hostPath.empty()) {
        return hostPath;
    }
    const size_t slash = hostPath.rfind('/');
    const size_t baseStart = slash == std::string::npos ? 0 : slash + 1;
    const std::string baseName = hostPath.substr(baseStart);

    const char *alternateName = nullptr;
    if(strcasecmp(baseName.c_str(), "sounds_hi.gla") == 0) {
        alternateName = "sounds.gla";
    } else if(strcasecmp(baseName.c_str(), "sounds.gla") == 0) {
        alternateName = "sounds_hi.gla";
    } else {
        return hostPath;
    }

    const int savedErrno = errno;
    const std::string candidate =
        hostPath.substr(0, baseStart) + alternateName;
    if(candidate.size() < PATH_MAX) {
        struct stat st = {};
        if(lstat(candidate.c_str(), &st) == 0) {
            errno = savedErrno;
            return candidate;
        }
        if(errno == ENOENT && !allowedRoot.empty()) {
            const std::string resolved =
                ResolveCaseInsensitiveHostPath(candidate, allowedRoot);
            if(resolved != candidate && resolved.size() < PATH_MAX &&
                    lstat(resolved.c_str(), &st) == 0) {
                errno = savedErrno;
                return resolved;
            }
        }
    }
    errno = savedErrno;
    return hostPath;
}

std::string ResolveFlattenedRootFSSymlink(
        const std::string &hostPath, const std::string &rootfsRoot) {
    if(hostPath.empty() || rootfsRoot.empty()) {
        return hostPath;
    }

    std::string root = rootfsRoot;
    while(root.size() > 1 && root.back() == '/') {
        root.pop_back();
    }
    if(root.empty() || root == "/") {
        return hostPath;
    }

    const std::string usrLibPrefix = root + "/usr/lib/";
    const std::string frameworksPrefix = root + "/System/Library/Frameworks/";
    const bool inUsrLib = hostPath.size() > usrLibPrefix.size() &&
        hostPath.compare(0, usrLibPrefix.size(), usrLibPrefix) == 0;
    const bool inFrameworks = hostPath.size() > frameworksPrefix.size() &&
        hostPath.compare(0, frameworksPrefix.size(), frameworksPrefix) == 0;
    if(!inUsrLib && !inFrameworks) {
        return hostPath;
    }

    const int savedErrno = errno;
    std::string current = hostPath;
    bool changed = false;

    for(int hop = 0; hop < 4; ++hop) {
        struct stat st = {};
        if(lstat(current.c_str(), &st) != 0 ||
                !S_ISREG(st.st_mode) ||
                st.st_size <= 0 ||
                st.st_size >= 256) {
            break;
        }

        const int fd = open(current.c_str(), O_RDONLY | O_NOFOLLOW);
        if(fd < 0) {
            break;
        }

        char buffer[256];
        size_t totalRead = 0;
        const size_t expectedSize = static_cast<size_t>(st.st_size);
        bool readFailed = false;
        while(totalRead < expectedSize) {
            const ssize_t n = read(
                fd, buffer + totalRead, expectedSize - totalRead);
            if(n < 0) {
                if(errno == EINTR) {
                    continue;
                }
                readFailed = true;
                break;
            }
            if(n == 0) {
                readFailed = true;
                break;
            }
            totalRead += static_cast<size_t>(n);
        }
        close(fd);
        if(readFailed || totalRead != expectedSize) {
            break;
        }

        if(totalRead >= 4) {
            uint32_t magic = 0;
            memcpy(&magic, buffer, sizeof(magic));
            if(magic == 0xfeedfaceu || magic == 0xcefaedfeu ||
                    magic == 0xfeedfacfu || magic == 0xcffaedfeu ||
                    magic == 0xcafebabeu || magic == 0xbebafecau) {
                break;
            }
        }

        bool hasInvalidByte = false;
        for(size_t i = 0; i < totalRead; ++i) {
            const char ch = buffer[i];
            if(ch == '\0' || ch == '\r' || ch == '\n') {
                hasInvalidByte = true;
                break;
            }
        }
        if(hasInvalidByte) {
            break;
        }

        const std::string target(buffer, totalRead);
        std::string guestRelative;
        if(target[0] == '/') {
            guestRelative = target;
        } else {
            const size_t slash = current.rfind('/');
            if(slash == std::string::npos || slash < root.size()) {
                break;
            }
            const std::string currentRelDir =
                current.substr(root.size(), slash - root.size());
            guestRelative = currentRelDir.empty()
                ? ("/" + target)
                : (currentRelDir + "/" + target);
        }

        // Reject any `..` traversal that would escape rootfsRoot.
        size_t depth = 0;
        bool escapesRoot = false;
        size_t cursor = 0;
        while(cursor < guestRelative.size()) {
            while(cursor < guestRelative.size() &&
                    guestRelative[cursor] == '/') {
                ++cursor;
            }
            const size_t start = cursor;
            while(cursor < guestRelative.size() &&
                    guestRelative[cursor] != '/') {
                ++cursor;
            }
            const size_t len = cursor - start;
            if(len == 0 || (len == 1 && guestRelative[start] == '.')) {
                continue;
            }
            if(len == 2 && guestRelative[start] == '.' &&
                    guestRelative[start + 1] == '.') {
                if(depth == 0) {
                    escapesRoot = true;
                    break;
                }
                --depth;
            } else {
                ++depth;
            }
        }
        if(escapesRoot) {
            break;
        }

        char normalizedRel[PATH_MAX];
        if(!NormalizeGuestAbsolutePath(guestRelative.c_str(), normalizedRel)) {
            break;
        }
        if(normalizedRel[0] != '/' || normalizedRel[1] == '\0') {
            break;
        }

        const std::string candidate = root + normalizedRel;
        if(candidate.size() >= PATH_MAX ||
                candidate.size() <= root.size() ||
                candidate.compare(0, root.size(), root) != 0 ||
                candidate[root.size()] != '/') {
            break;
        }
        if(candidate == current) {
            break;
        }

        struct stat cst = {};
        if(lstat(candidate.c_str(), &cst) != 0) {
            break;
        }

        current = candidate;
        changed = true;

        if(S_ISLNK(cst.st_mode) ||
                !S_ISREG(cst.st_mode) ||
                cst.st_size <= 0 ||
                cst.st_size >= 256) {
            break;
        }
    }

    if(!changed || current.size() >= PATH_MAX) {
        errno = savedErrno;
        return hostPath;
    }

    struct stat finalStat = {};
    if(stat(current.c_str(), &finalStat) != 0) {
        errno = savedErrno;
        return hostPath;
    }

    errno = savedErrno;
    return current;
}

} // anonymous namespace

// Returns true if a target path starts with base
bool LC32Filesystem::isSubpath(const string& target, const string& base) {
    size_t baseSize = base.size();
    if(target.size() < baseSize) {
        return false;
    }
    const char *lastChar = &target[baseSize];
    return target.rfind(base, 0) == 0 && (*lastChar == 0 || *lastChar == '/');
}

void LC32Filesystem::addMountpoint(string guest, string host) {
    char realHostPath[PATH_MAX];
    if(realpath(host.c_str(), realHostPath) == nullptr) {
        return;
    }
    guestmpVec.push_back(guest);
    hostmpVec.push_back(realHostPath);
}

// Translate path between emulated mount point paths
bool LC32Filesystem::pathLeftToRight(vector<string> leftVec, vector<string> rightVec, const char *input, char *output) {
    if(input == nullptr || output == nullptr) {
        errno = EFAULT;
        return false;
    }
    if(input[0] != '/') {
        // guest->host catches relative paths beforehand; host->guest paths
        // must always be absolute.
        errno = EINVAL;
        return false;
    }

    string rightRootfsPath;
    vector<string>::iterator rmp, lmp;
    for(rmp = rightVec.begin(), lmp = leftVec.begin(); rmp < rightVec.end(); rmp++, lmp++) {
        if(*lmp == "/") {
          // make sure we don't append / twice
          rightRootfsPath = *rmp;
        } else if(isSubpath(input, *lmp)) {
            size_t leftmpLen = lmp->size();
            input += leftmpLen;
            // make sure we don't append / twice
            const int length = snprintf(
                output, PATH_MAX, "%s%s",
                (*rmp == "/" && input[0] != 0) ? "" : rmp->c_str(),
                input);
            if(length < 0 || length >= PATH_MAX) {
                errno = ENAMETOOLONG;
                return false;
            }
            return true;
        }
    }

    const int length = snprintf(
        output, PATH_MAX, "%s%s", rightRootfsPath.c_str(), input);
    if(length < 0 || length >= PATH_MAX) {
        errno = ENAMETOOLONG;
        return false;
    }
    return true;
}

bool LC32Filesystem::pathGuestToHost(const char *input, char *output) {
    if(input == nullptr || output == nullptr) {
        errno = EFAULT;
        return false;
    }
    if(input[0] == '\0') {
        errno = ENOENT;
        return false;
    }
    // FIXME: resolving guest symlink (eg /tmp -> /private/var/tmp -> (host)/tmp)
    char normalizedPath[PATH_MAX];
    if(input[0] != '/') {
        // relative path is more complex as we have to prepend cwd then translate the path back and forth
        char hostCWD[PATH_MAX];
        char guestCWD[PATH_MAX];
        char guestPath[PATH_MAX];
        if(getcwd(hostCWD, sizeof(hostCWD)) == nullptr ||
                !pathHostToGuest(hostCWD, guestCWD)) {
            return false;
        }
        const int length = snprintf(
            guestPath, sizeof(guestPath), "%s/%s", guestCWD, input);
        if(length < 0 || length >= static_cast<int>(sizeof(guestPath))) {
            errno = ENAMETOOLONG;
            return false;
        }
        if(!NormalizeGuestAbsolutePath(guestPath, normalizedPath)) {
            return false;
        }
    } else if(!NormalizeGuestAbsolutePath(input, normalizedPath)) {
        return false;
    }

    static const char kLegacyFontCachePrefix[] = "/System/Library/Fonts/Cache";
    static const size_t kLegacyFontCachePrefixLen =
        sizeof(kLegacyFontCachePrefix) - 1;
    const char *legacyFontEnv = getenv("LC32_LEGACY_FONT_FOLDER");
    if((legacyFontEnv == nullptr || strcmp(legacyFontEnv, "0") != 0) &&
            strncmp(normalizedPath, kLegacyFontCachePrefix,
                kLegacyFontCachePrefixLen) == 0 &&
            (normalizedPath[kLegacyFontCachePrefixLen] == '\0' ||
             normalizedPath[kLegacyFontCachePrefixLen] == '/')) {
        const char *hostFontDir = LC32LegacyFontFolderHostPath();
        if(hostFontDir != nullptr && hostFontDir[0] != '\0') {
            const char *remainder = normalizedPath + kLegacyFontCachePrefixLen;
            const int length = snprintf(
                output, PATH_MAX, "%s%s", hostFontDir, remainder);
            if(length < 0 || length >= PATH_MAX) {
                errno = ENAMETOOLONG;
                return false;
            }
            return true;
        }
    }

    if(!pathLeftToRight(
            guestmpVec, hostmpVec, normalizedPath, output)) {
        return false;
    }

    const int savedErrno = errno;
    struct stat st = {};
    if(lstat(output, &st) != 0 && errno == ENOENT) {
        const std::string hostPath(output);
        std::string bestRoot;
        for(size_t i = 0; i < hostmpVec.size() && i < guestmpVec.size(); ++i) {
            const std::string &candidateRoot = hostmpVec[i];
            if(IsSafeCaseInsensitiveRoot(candidateRoot) &&
                    hostPath.size() > candidateRoot.size() &&
                    isSubpath(hostPath, candidateRoot) &&
                    candidateRoot.size() > bestRoot.size()) {
                bestRoot = candidateRoot;
            }
        }
        const char *guestHomeEnv = getenv("LC32_GUEST_HOME");
        if(guestHomeEnv != nullptr && guestHomeEnv[0] == '/') {
            const std::string guestHomeRoot(guestHomeEnv);
            if(IsSafeCaseInsensitiveRoot(guestHomeRoot) &&
                    hostPath.size() > guestHomeRoot.size() &&
                    isSubpath(hostPath, guestHomeRoot) &&
                    guestHomeRoot.size() > bestRoot.size()) {
                bestRoot = guestHomeRoot;
            }
        }
        if(!bestRoot.empty()) {
            const std::string resolved =
                ResolveCaseInsensitiveHostPath(hostPath, bestRoot);
            if(resolved != hostPath && resolved.size() < PATH_MAX) {
                memcpy(output, resolved.c_str(), resolved.size() + 1);
            }
        }
        if(lstat(output, &st) != 0 && errno == ENOENT) {
            const std::string currentPath(output);
            const std::string fallback =
                TryGameloftSoundArchiveFallback(currentPath, bestRoot);
            if(fallback != currentPath && fallback.size() < PATH_MAX) {
                memcpy(output, fallback.c_str(), fallback.size() + 1);
            }
        }
    }

    std::string rootfsRoot;
    for(size_t i = 0; i < guestmpVec.size() && i < hostmpVec.size(); ++i) {
        if(guestmpVec[i] == "/") {
            rootfsRoot = hostmpVec[i];
        }
    }
    if(!rootfsRoot.empty() && rootfsRoot != "/") {
        const std::string currentPath(output);
        const std::string resolved =
            ResolveFlattenedRootFSSymlink(currentPath, rootfsRoot);
        if(resolved != currentPath && resolved.size() < PATH_MAX) {
            memcpy(output, resolved.c_str(), resolved.size() + 1);
        }
    }

    errno = savedErrno;
    return true;
}

bool LC32Filesystem::pathGuestToHost(u32 inputAddr, char *output) {
    const int error = LC32GuestPathToHost(inputAddr, output);
    if(error != 0) {
        errno = error;
        return false;
    }
    return true;
}

bool LC32Filesystem::pathHostToGuest(const char *input, char *output) {
    if(input == nullptr || output == nullptr) {
        errno = EFAULT;
        return false;
    }
    return pathLeftToRight(hostmpVec, guestmpVec, input, output);
}

bool LC32Filesystem::pathHostToGuest(const char *input, u32 outputAddr) {
    if(input == nullptr || outputAddr == 0) {
        errno = EFAULT;
        return false;
    }
    DynarmicHostString output(outputAddr);
    if(output.hostPtr == nullptr) {
        errno = EFAULT;
        return false;
    }
    return pathLeftToRight(hostmpVec, guestmpVec, input, output.hostPtrForWriting());
}

namespace {

bool EnsureParentDirectories(const std::string &filePath) {
    const size_t lastSlash = filePath.rfind('/');
    if(lastSlash == std::string::npos || lastSlash == 0) {
        return true;
    }
    const std::string dirPath = filePath.substr(0, lastSlash);
    struct stat st = {};
    if(stat(dirPath.c_str(), &st) == 0) {
        return S_ISDIR(st.st_mode);
    }
    std::string current;
    current.reserve(dirPath.size());
    size_t cursor = 0;
    while(cursor < dirPath.size()) {
        if(dirPath[cursor] == '/') {
            current.push_back('/');
            ++cursor;
            continue;
        }
        const size_t start = cursor;
        while(cursor < dirPath.size() && dirPath[cursor] != '/') {
            ++cursor;
        }
        current.append(dirPath, start, cursor - start);
        if(mkdir(current.c_str(), 0755) != 0 && errno != EEXIST) {
            return false;
        }
    }
    return true;
}

bool ComputeBundleCoWDestination(
        const char *hostPath, std::string *outCowPath) {
    if(hostPath == nullptr || hostPath[0] != '/' || outCowPath == nullptr) {
        return false;
    }
    const char *guestHomeEnv = getenv("LC32_GUEST_HOME");
    if(guestHomeEnv == nullptr || guestHomeEnv[0] != '/') {
        return false;
    }
    std::string guestHome(guestHomeEnv);
    while(guestHome.size() > 1 && guestHome.back() == '/') {
        guestHome.pop_back();
    }
    if(guestHome == "/" || guestHome.empty()) {
        return false;
    }
    const std::string cowRoot =
        guestHome + "/Library/Caches/LC32BundleCoW";
    std::string path(hostPath);
    if(path.compare(0, cowRoot.size(), cowRoot) == 0 &&
            (path.size() == cowRoot.size() || path[cowRoot.size()] == '/')) {
        return false;
    }

    // Locate the innermost `.app/` bundle prefix containing hostPath.
    const std::string marker = ".app/";
    size_t pos = path.find(marker);
    if(pos == std::string::npos) {
        return false;
    }
    const size_t bundleSlash = pos + marker.size() - 1;
    const std::string bundleDir = path.substr(0, bundleSlash);
    const std::string relPath = path.substr(bundleSlash + 1);
    if(relPath.empty() || relPath.find("..") != std::string::npos) {
        return false;
    }
    // Check that this path is inside the main executable's .app bundle or
    // that the bundle directory itself is not writable (read-only app bundle).
    bool isMainBundle = false;
    if(const char *execEnv = getenv("LC32_GUEST_EXECUTABLE")) {
        std::string execStr(execEnv);
        const size_t execSlash = execStr.rfind('/');
        if(execSlash != std::string::npos &&
                execStr.compare(0, execSlash, bundleDir) == 0) {
            isMainBundle = true;
        }
    }
    if(!isMainBundle && access(bundleDir.c_str(), W_OK) == 0) {
        return false;
    }
    std::string candidate = cowRoot + "/" + relPath;
    if(candidate.size() >= PATH_MAX) {
        return false;
    }
    *outCowPath = std::move(candidate);
    return true;
}

bool CopyRegularFileToCoW(const char *source, const char *destination) {
    if(!EnsureParentDirectories(destination)) {
        return false;
    }
    if(copyfile(source, destination, nullptr,
            COPYFILE_DATA | COPYFILE_STAT) == 0) {
        (void)chmod(destination, 0644);
        return true;
    }
    const int srcFd = open(source, O_RDONLY | O_CLOEXEC);
    if(srcFd < 0) {
        return false;
    }
    const int dstFd = open(destination,
        O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if(dstFd < 0) {
        const int saved = errno;
        close(srcFd);
        return saved == EEXIST;
    }
    char buf[16384];
    bool ok = true;
    for(;;) {
        const ssize_t n = read(srcFd, buf, sizeof(buf));
        if(n < 0) {
            if(errno == EINTR) continue;
            ok = false;
            break;
        }
        if(n == 0) break;
        size_t written = 0;
        while(written < static_cast<size_t>(n)) {
            const ssize_t w = write(dstFd, buf + written,
                static_cast<size_t>(n) - written);
            if(w < 0) {
                if(errno == EINTR) continue;
                ok = false;
                break;
            }
            written += static_cast<size_t>(w);
        }
        if(!ok) break;
    }
    close(srcFd);
    close(dstFd);
    if(!ok) {
        (void)unlink(destination);
    }
    return ok;
}

} // anonymous namespace

bool LC32ResolveExistingBundleCoWPath(char hostPath[PATH_MAX]) {
    std::string cowPath;
    if(!ComputeBundleCoWDestination(hostPath, &cowPath)) {
        return false;
    }
    struct stat st = {};
    if(lstat(cowPath.c_str(), &st) == 0) {
        memcpy(hostPath, cowPath.c_str(), cowPath.size() + 1);
        return true;
    }
    return false;
}

int LC32ApplyBundleCoWAndCaseMatch(int oflag, char hostPath[PATH_MAX]) {
    if(hostPath == nullptr || hostPath[0] == '\0') {
        return 0;
    }

    const int savedErrno = errno;
    const bool wantsWrite =
        (oflag & (O_WRONLY | O_RDWR | O_CREAT | O_TRUNC)) != 0;

    // 1. Inside guestHome, for O_CREAT resolve an existing case-insensitive
    // match before creating a duplicate file on case-sensitive volumes.
    if((oflag & O_CREAT) != 0) {
        if(const char *guestHomeEnv = getenv("LC32_GUEST_HOME")) {
            if(guestHomeEnv[0] == '/') {
                std::string guestHome(guestHomeEnv);
                while(guestHome.size() > 1 && guestHome.back() == '/') {
                    guestHome.pop_back();
                }
                const std::string pathStr(hostPath);
                const bool withinGuestHome =
                    pathStr.size() > guestHome.size() &&
                    pathStr.compare(0, guestHome.size(), guestHome) == 0 &&
                    pathStr[guestHome.size()] == '/';
                if(IsSafeCaseInsensitiveRoot(guestHome) && withinGuestHome) {
                    struct stat st = {};
                    if(lstat(hostPath, &st) != 0 && errno == ENOENT) {
                        const std::string matched =
                            ResolveCaseInsensitiveHostPath(pathStr, guestHome);
                        if(matched != pathStr && matched.size() < PATH_MAX) {
                            memcpy(hostPath, matched.c_str(),
                                matched.size() + 1);
                        }
                    }
                }
            }
        }
    }

    // 2. Copy-on-Write redirect for read-only .app bundle files (e.g. Scarface):
    // if a CoW copy already exists serve it for reads too; on write/create,
    // redirect into <guestHome>/Library/Caches/LC32BundleCoW/.
    std::string cowPath;
    if(ComputeBundleCoWDestination(hostPath, &cowPath)) {
        struct stat cowStat = {};
        if(lstat(cowPath.c_str(), &cowStat) == 0) {
            memcpy(hostPath, cowPath.c_str(), cowPath.size() + 1);
            errno = savedErrno;
            return 0;
        }
        if(wantsWrite) {
            struct stat origStat = {};
            const bool origExists = (stat(hostPath, &origStat) == 0);
            const bool origWritable = origExists &&
                (access(hostPath, W_OK) == 0);
            if(!origWritable) {
                if(origExists && S_ISREG(origStat.st_mode)) {
                    (void)CopyRegularFileToCoW(hostPath, cowPath.c_str());
                } else {
                    (void)EnsureParentDirectories(cowPath);
                }
                memcpy(hostPath, cowPath.c_str(), cowPath.size() + 1);
            }
        }
    }

    errno = savedErrno;
    return 0;
}

#if 0
void test() {
    LC32Filesystem fs;
    fs.addMountpoint("/var/mobile", "/var/tmp");
    fs.addMountpoint("/rootfs", "/");
    fs.addMountpoint("/", "/var/mobile/rootfs");
    char buffer[PATH_MAX];
    
    // host to guest rootfs
    bzero(buffer, PATH_MAX);
    fs.pathHostToGuest("/var/mobile/rootfs/var/mobile/hello.txt", buffer);
    printf("path=%s\n", buffer);
    
    // host to guest unmounted
    bzero(buffer, PATH_MAX);
    fs.pathHostToGuest("/var/unmounted/tmp/mobile/fake/hello.txt", buffer);
    printf("path=%s\n", buffer);
    
    // host to guest mounted
    bzero(buffer, PATH_MAX);
    fs.pathHostToGuest("/var/tmp/test/fake/hello.txt", buffer);
    printf("path=%s\n", buffer);
    
    // guest to host rootfs
    bzero(buffer, PATH_MAX);
    fs.pathGuestToHost("/rootfs", buffer);
    printf("GTHpath=%s\n", buffer);
    
    // guest to host rootfs
    bzero(buffer, PATH_MAX);
    fs.pathGuestToHost("/rootfs/var/mobile/test.txt", buffer);
    printf("GTHpath=%s\n", buffer);
    
    // guest mounted to host
    bzero(buffer, PATH_MAX);
    fs.pathGuestToHost("/var/mobile/test.txt", buffer);
    printf("GTHpath=%s\n", buffer);
    
    // guest to host rootfs
    bzero(buffer, PATH_MAX);
    fs.pathGuestToHost("/System/Library/test.txt", buffer);
    printf("GTHpath=%s\n", buffer);
}
#endif
