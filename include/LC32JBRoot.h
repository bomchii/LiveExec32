/*
 * Copyright (c) LiveExec32 contributors.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#ifndef LC32_JBROOT_H
#define LC32_JBROOT_H

#include <dlfcn.h>
#include <dirent.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef const char *(*LC32JBRootFn)(const char *);

static inline bool LC32JBRoot_CopyString(
        char *out, size_t outCap, const char *src) {
    if(out == NULL || outCap == 0 || src == NULL) {
        return false;
    }
    const size_t len = strlen(src);
    if(len >= outCap) {
        out[0] = '\0';
        return false;
    }
    memcpy(out, src, len + 1);
    return true;
}

static inline bool LC32JBRoot_CopyNormalizedPrefix(
        const char *src, char *outPrefix, size_t outCap) {
    if(src == NULL || outPrefix == NULL || outCap == 0 || src[0] != '/') {
        return false;
    }
    size_t len = strlen(src);
    while(len > 1 && src[len - 1] == '/') {
        len--;
    }
    if(len >= outCap) {
        outPrefix[0] = '\0';
        return false;
    }
    memcpy(outPrefix, src, len);
    outPrefix[len] = '\0';
    return true;
}

static inline bool LC32JBRoot_JoinPath(
        const char *prefix, const char *rel, char *out, size_t outCap) {
    if(prefix == NULL || rel == NULL || out == NULL || outCap == 0) {
        return false;
    }
    size_t prefixLen = strlen(prefix);
    while(prefixLen > 0 && prefix[prefixLen - 1] == '/') {
        prefixLen--;
    }
    if(prefixLen > (size_t)INT_MAX) {
        out[0] = '\0';
        return false;
    }

    const char *relPart = rel;
    while(*relPart == '/') {
        relPart++;
    }

    int written = 0;
    if(relPart[0] == '\0') {
        if(prefixLen == 0) {
            written = snprintf(out, outCap, "/");
        } else {
            written = snprintf(out, outCap, "%.*s", (int)prefixLen, prefix);
        }
    } else if(prefixLen == 0) {
        written = snprintf(out, outCap, "/%s", relPart);
    } else {
        written = snprintf(out, outCap, "%.*s/%s",
            (int)prefixLen, prefix, relPart);
    }

    if(written < 0 || (size_t)written >= outCap) {
        out[0] = '\0';
        return false;
    }
    return true;
}

static inline LC32JBRootFn LC32JBRoot_LookupDynamicFn(void) {
    void *symbol = dlsym(RTLD_DEFAULT, "jbroot");
    LC32JBRootFn fn = NULL;
    if(symbol != NULL) {
        memcpy(&fn, &symbol, sizeof(fn));
    }
    return fn;
}

static inline bool LC32JBRoot_FindPrefixFromDyld(
        char *outPrefix, size_t outCap) {
    static const char kMarker[] = "/.jbroot-";
    const size_t markerLen = sizeof(kMarker) - 1;
    const uint32_t imageCount = _dyld_image_count();

    for(uint32_t index = 0; index < imageCount; index++) {
        const char *imageName = _dyld_get_image_name(index);
        if(imageName == NULL) {
            continue;
        }
        const char *marker = strstr(imageName, kMarker);
        if(marker == NULL) {
            continue;
        }
        const char *end = marker + markerLen;
        while(*end != '\0' && *end != '/') {
            end++;
        }
        if(end == marker + markerLen) {
            continue;
        }
        const size_t prefixLen = (size_t)(end - imageName);
        if(prefixLen == 0 || prefixLen >= outCap) {
            continue;
        }
        memcpy(outPrefix, imageName, prefixLen);
        outPrefix[prefixLen] = '\0';
        if(access(outPrefix, F_OK) == 0) {
            return true;
        }
        outPrefix[0] = '\0';
    }
    return false;
}

static inline bool LC32JBRoot_FindPrefixInContainers(
        char *outPrefix, size_t outCap) {
    static const char *const kContainerDirs[] = {
        "/var/containers/Bundle/Application",
        "/private/var/containers/Bundle/Application"
    };
    static const char kEntryPrefix[] = ".jbroot-";
    const size_t entryPrefixLen = sizeof(kEntryPrefix) - 1;
    static const char kAppBinary[] = "/Applications/LiveExec32.app/LiveExec32";

    char fallbackPrefix[PATH_MAX];
    fallbackPrefix[0] = '\0';

    for(size_t dirIndex = 0;
            dirIndex < sizeof(kContainerDirs) / sizeof(kContainerDirs[0]);
            dirIndex++) {
        const char *dirPath = kContainerDirs[dirIndex];
        DIR *dir = opendir(dirPath);
        if(dir == NULL) {
            continue;
        }
        struct dirent *entry = NULL;
        while((entry = readdir(dir)) != NULL) {
            const char *name = entry->d_name;
            if(strncmp(name, kEntryPrefix, entryPrefixLen) != 0 ||
                    name[entryPrefixLen] == '\0') {
                continue;
            }
            char candidate[PATH_MAX];
            if(!LC32JBRoot_JoinPath(dirPath, name, candidate, sizeof(candidate))) {
                continue;
            }
            if(access(candidate, F_OK) != 0) {
                continue;
            }
            char appPath[PATH_MAX];
            if(LC32JBRoot_JoinPath(candidate, kAppBinary, appPath, sizeof(appPath)) &&
                    access(appPath, F_OK) == 0) {
                closedir(dir);
                return LC32JBRoot_CopyNormalizedPrefix(candidate, outPrefix, outCap);
            }
            if(fallbackPrefix[0] == '\0') {
                (void)LC32JBRoot_CopyString(
                    fallbackPrefix, sizeof(fallbackPrefix), candidate);
            }
        }
        closedir(dir);
    }

    if(fallbackPrefix[0] != '\0') {
        return LC32JBRoot_CopyNormalizedPrefix(fallbackPrefix, outPrefix, outCap);
    }
    return false;
}

static inline bool LC32JBRoot_FindPathInContainers(
        const char *normRel, char *outPath, size_t outCap) {
    static const char *const kContainerDirs[] = {
        "/var/containers/Bundle/Application",
        "/private/var/containers/Bundle/Application"
    };
    static const char kEntryPrefix[] = ".jbroot-";
    const size_t entryPrefixLen = sizeof(kEntryPrefix) - 1;

    for(size_t dirIndex = 0;
            dirIndex < sizeof(kContainerDirs) / sizeof(kContainerDirs[0]);
            dirIndex++) {
        const char *dirPath = kContainerDirs[dirIndex];
        DIR *dir = opendir(dirPath);
        if(dir == NULL) {
            continue;
        }
        struct dirent *entry = NULL;
        while((entry = readdir(dir)) != NULL) {
            const char *name = entry->d_name;
            if(strncmp(name, kEntryPrefix, entryPrefixLen) != 0 ||
                    name[entryPrefixLen] == '\0') {
                continue;
            }
            char prefix[PATH_MAX];
            if(!LC32JBRoot_JoinPath(dirPath, name, prefix, sizeof(prefix))) {
                continue;
            }
            char candidate[PATH_MAX];
            if(LC32JBRoot_JoinPath(prefix, normRel, candidate, sizeof(candidate)) &&
                    access(candidate, F_OK) == 0) {
                closedir(dir);
                return LC32JBRoot_CopyString(outPath, outCap, candidate);
            }
        }
        closedir(dir);
    }
    return false;
}

static inline bool LC32ResolveJBRootPrefix(char *outPrefix, size_t outCap) {
    if(outPrefix == NULL || outCap == 0) {
        return false;
    }
    outPrefix[0] = '\0';

    /* 1. Explicit environment override. */
    const char *envPrefix = getenv("LC32_JBROOT");
    if(envPrefix != NULL && envPrefix[0] == '/' &&
            access(envPrefix, F_OK) == 0) {
        return LC32JBRoot_CopyNormalizedPrefix(envPrefix, outPrefix, outCap);
    }

    /* 2. Dynamic RootHide jbroot() symbol. */
    const LC32JBRootFn jbrootFn = LC32JBRoot_LookupDynamicFn();
    if(jbrootFn != NULL) {
        const char *resolved = jbrootFn("/");
        if(resolved != NULL && resolved[0] == '/' &&
                access(resolved, F_OK) == 0) {
            return LC32JBRoot_CopyNormalizedPrefix(resolved, outPrefix, outCap);
        }
    }

    /* 3. Loaded dyld image path containing "/.jbroot-". */
    if(LC32JBRoot_FindPrefixFromDyld(outPrefix, outCap)) {
        return true;
    }

    /* 4. Container scan for ".jbroot-*" directories. */
    if(LC32JBRoot_FindPrefixInContainers(outPrefix, outCap)) {
        return true;
    }

    /* 5. Standard rootless prefix. */
    if(access("/var/jb", F_OK) == 0) {
        return LC32JBRoot_CopyString(outPrefix, outCap, "/var/jb");
    }

    outPrefix[0] = '\0';
    return false;
}

static inline const char *LC32ResolveJBRootPath(
        const char *relativePath, char *outPath, size_t outCap) {
    if(relativePath == NULL || outPath == NULL || outCap == 0) {
        return NULL;
    }
    outPath[0] = '\0';

    char normRel[PATH_MAX];
    const int normLen = (relativePath[0] == '/')
        ? snprintf(normRel, sizeof(normRel), "%s", relativePath)
        : snprintf(normRel, sizeof(normRel), "/%s", relativePath);
    if(normLen < 0 || (size_t)normLen >= sizeof(normRel)) {
        return NULL;
    }

    /* Priority 1: LC32_JBROOT environment override. */
    const char *envPrefix = getenv("LC32_JBROOT");
    if(envPrefix != NULL && envPrefix[0] == '/') {
        char candidate[PATH_MAX];
        if(LC32JBRoot_JoinPath(envPrefix, normRel, candidate, sizeof(candidate)) &&
                access(candidate, F_OK) == 0) {
            return LC32JBRoot_CopyString(outPath, outCap, candidate) ? outPath : NULL;
        }
    }

    /* Priority 2: Dynamic RootHide jbroot() symbol. */
    const LC32JBRootFn jbrootFn = LC32JBRoot_LookupDynamicFn();
    if(jbrootFn != NULL) {
        const char *resolved = jbrootFn(normRel);
        if(resolved != NULL && resolved[0] != '\0' &&
                access(resolved, F_OK) == 0) {
            return LC32JBRoot_CopyString(outPath, outCap, resolved) ? outPath : NULL;
        }
    }

    /* Priority 3: libroot helper when <libroot.h> was included first. */
#ifdef JBROOT_PATH_CSTRING
    {
        char tmp[PATH_MAX];
        tmp[0] = '\0';
        const char *librootPath = libroot_dyn_jbrootpath(normRel, tmp);
        if(librootPath != NULL && librootPath[0] != '\0' &&
                (access(librootPath, F_OK) == 0 ||
                 getenv("LC32_TEST_INSTALLED_FRAMEWORKS") != NULL ||
                 getenv("LC32_TEST_INSTALLED_LAUNCHER") != NULL)) {
            return LC32JBRoot_CopyString(outPath, outCap, librootPath) ? outPath : NULL;
        }
    }
#endif

    /* Priority 4: Loaded dyld image path containing "/.jbroot-". */
    {
        char dyldPrefix[PATH_MAX];
        if(LC32JBRoot_FindPrefixFromDyld(dyldPrefix, sizeof(dyldPrefix))) {
            char candidate[PATH_MAX];
            if(LC32JBRoot_JoinPath(dyldPrefix, normRel, candidate, sizeof(candidate)) &&
                    access(candidate, F_OK) == 0) {
                return LC32JBRoot_CopyString(outPath, outCap, candidate) ? outPath : NULL;
            }
        }
    }

    /* Priority 5: Container scan for ".jbroot-*" containing relative path. */
    if(LC32JBRoot_FindPathInContainers(normRel, outPath, outCap)) {
        return outPath;
    }

    /* Priority 6: Fallback to /var/jb<rel> if /var/jb exists, else <rel>. */
    if(access("/var/jb", F_OK) == 0) {
        return LC32JBRoot_JoinPath("/var/jb", normRel, outPath, outCap) ? outPath : NULL;
    }
    return LC32JBRoot_CopyString(outPath, outCap, normRel) ? outPath : NULL;
}

static inline bool LC32IsRootHideEnvironment(void) {
    const char *envPrefix = getenv("LC32_JBROOT");
    if(envPrefix != NULL && strstr(envPrefix, ".jbroot-") != NULL) {
        return true;
    }
    if(LC32JBRoot_LookupDynamicFn() != NULL) {
        return true;
    }
    const uint32_t imageCount = _dyld_image_count();
    for(uint32_t index = 0; index < imageCount; index++) {
        const char *imageName = _dyld_get_image_name(index);
        if(imageName != NULL && strstr(imageName, "/.jbroot-") != NULL) {
            return true;
        }
    }
    char prefix[PATH_MAX];
    if(LC32ResolveJBRootPrefix(prefix, sizeof(prefix)) &&
            strstr(prefix, "/.jbroot-") != NULL) {
        return true;
    }
    return false;
}

#endif /* LC32_JBROOT_H */
