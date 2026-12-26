#import "block_bridge.h"

#import "bridge.h"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <pthread.h>
#include <unordered_map>

extern "C" id objc_autorelease(id object);
extern "C" id objc_retain(id object);
extern "C" void objc_release(id object);

namespace {

struct GuestBlockLiteral32 {
    u32 isa;
    u32 flags;
    u32 reserved;
    u32 invoke;
    u32 descriptor;
};

constexpr u32 BlockHasCopyDispose = 1U << 25;
constexpr u32 BlockHasSignature = 1U << 30;
constexpr size_t MaxLogicalArguments = 8;
constexpr size_t MaxHostArgumentSlots = 8;
constexpr size_t MaxGuestArgumentWords = 32;

struct LC32CGPoint64 { double x, y; };
struct LC32CGSize64 { double width, height; };
struct LC32CGRect64 { LC32CGPoint64 origin; LC32CGSize64 size; };
struct LC32CGAffineTransform64 { double a, b, c, d, tx, ty; };
struct LC32UIEdgeInsets64 { double top, left, bottom, right; };

struct LC32CGPoint32 { float x, y; };
struct LC32CGSize32 { float width, height; };
struct LC32CGRect32 { LC32CGPoint32 origin; LC32CGSize32 size; };
struct LC32CGAffineTransform32 { float a, b, c, d, tx, ty; };
struct LC32UIEdgeInsets32 { float top, left, bottom, right; };

static_assert(sizeof(LC32CGPoint32) == 8, "unexpected CGPoint32 size");
static_assert(sizeof(LC32CGSize32) == 8, "unexpected CGSize32 size");
static_assert(sizeof(LC32CGRect32) == 16, "unexpected CGRect32 size");
static_assert(sizeof(LC32CGAffineTransform32) == 24, "unexpected CGAffineTransform32 size");
static_assert(sizeof(LC32UIEdgeInsets32) == 16, "unexpected UIEdgeInsets32 size");

struct LC32CMTime24 {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
};
static_assert(sizeof(LC32CMTime24) == 24, "unexpected CMTime size");
static_assert(offsetof(LC32CMTime24, timescale) == 8,
              "unexpected CMTime timescale offset");
static_assert(offsetof(LC32CMTime24, flags) == 12,
              "unexpected CMTime flags offset");
static_assert(offsetof(LC32CMTime24, epoch) == 16,
              "unexpected CMTime epoch offset");

static pthread_once_t GuestBlockTraceOnce = PTHREAD_ONCE_INIT;
static bool GuestBlockTraceIsEnabled;
static std::atomic<u64> GuestBlockTraceSequence{0};

static void InitializeGuestBlockTrace() {
    const char *value = getenv("LC32_BLOCK_TRACE");
    GuestBlockTraceIsEnabled =
        value != nullptr && value[0] != '\0' && strcmp(value, "0") != 0;
}

static bool GuestBlockTraceEnabled() {
    pthread_once(&GuestBlockTraceOnce, InitializeGuestBlockTrace);
    return GuestBlockTraceIsEnabled;
}

enum class BlockValueKind : uint32_t {
    Void = LC32GuestBlockValueVoid,
    Object = LC32GuestBlockValueObject,
    SignedChar = LC32GuestBlockValueSignedChar,
    Signed32 = LC32GuestBlockValueSigned32,
    Unsigned32 = LC32GuestBlockValueUnsigned32,
    Signed64 = LC32GuestBlockValueSigned64,
    Unsigned64 = LC32GuestBlockValueUnsigned64,
    Range = LC32GuestBlockValueRange,
    CharPointer = LC32GuestBlockValueCharPointer,
    ObjectPointer = LC32GuestBlockValueObjectPointer,
    Float = LC32GuestBlockValueFloat,
    Double = LC32GuestBlockValueDouble,
    CMTime = LC32GuestBlockValueCMTime,
    CGPoint = LC32GuestBlockValueCGPoint,
    CGSize = LC32GuestBlockValueCGSize,
    CGRect = LC32GuestBlockValueCGRect,
    CGAffineTransform = LC32GuestBlockValueCGAffineTransform,
    UIEdgeInsets = LC32GuestBlockValueUIEdgeInsets,
    // Host-direct-only encodings. These are not part of the fixed
    // LC32GuestBlockCallbackDescriptor guest-executor ABI.
    Signed32Pointer = 101,
    Unsigned32Pointer = 102,
    Signed64Pointer = 103,
    Unsigned64Pointer = 104,
};

static bool IsPointerValueKind(BlockValueKind kind) {
    switch(kind) {
        case BlockValueKind::CharPointer:
        case BlockValueKind::ObjectPointer:
        case BlockValueKind::Signed32Pointer:
        case BlockValueKind::Unsigned32Pointer:
        case BlockValueKind::Signed64Pointer:
        case BlockValueKind::Unsigned64Pointer:
            return true;
        default:
            return false;
    }
}

static bool IsHostOnlyValueKind(BlockValueKind kind) {
    return static_cast<uint32_t>(kind) >= 100;
}

static bool IsFloatingOrCMTimeKind(BlockValueKind kind) {
    switch(kind) {
        case BlockValueKind::Float:
        case BlockValueKind::Double:
        case BlockValueKind::CMTime:
        case BlockValueKind::CGPoint:
        case BlockValueKind::CGSize:
        case BlockValueKind::CGRect:
        case BlockValueKind::CGAffineTransform:
        case BlockValueKind::UIEdgeInsets:
            return true;
        default:
            return false;
    }
}

struct BlockSignature {
    BlockValueKind result = BlockValueKind::Void;
    std::array<BlockValueKind, MaxLogicalArguments> arguments = {};
    size_t argumentCount = 0;
    size_t hostArgumentSlots = 0;
};

class GuestBlockContext {
public:
    GuestBlockContext(u32 block, const GuestBlockLiteral32 &literal,
                      const BlockSignature &signature,
                      const char *encoding)
        : block(block), literal(literal), signature(signature) {
        strlcpy(this->encoding, encoding, sizeof(this->encoding));
    }

    ~GuestBlockContext() { LC32ReleaseGuestBlock(block); }

    u32 block;
    GuestBlockLiteral32 literal;
    BlockSignature signature;
    char encoding[128] = {};
};

static void TraceGuestBlockCreation(u32 originalBlock, u32 copiedBlock,
                                    const GuestBlockLiteral32 &literal,
                                    const char *encoding) {
    if(!GuestBlockTraceEnabled()) return;

    u32 blockSize = 0;
    if(literal.descriptor) {
        (void)Dynarmic_mem_1read(
            literal.descriptor + sizeof(u32), sizeof(blockSize),
            reinterpret_cast<char *>(&blockSize));
    }
    blockSize = std::min<u32>(blockSize, 64);
    std::array<u32, 16> words = {};
    if(blockSize) {
        (void)Dynarmic_mem_1read(
            copiedBlock, blockSize, reinterpret_cast<char *>(words.data()));
    }

    const u64 sequence = GuestBlockTraceSequence.fetch_add(
        1, std::memory_order_relaxed);
    fprintf(stderr,
        "LC32 block[%llu]: create original=0x%08x copy=0x%08x "
        "invoke=0x%08x flags=0x%08x descriptor=0x%08x size=%u "
        "signature=%s words=",
        (unsigned long long)sequence, originalBlock, copiedBlock,
        literal.invoke, literal.flags, literal.descriptor, blockSize,
        encoding ?: "(null)");
    for(size_t index = 0; index < blockSize / sizeof(u32); index++) {
        fprintf(stderr, "%s%08x", index ? "," : "", words[index]);
    }
    fputc('\n', stderr);
    fflush(stderr);
}

static void TraceGuestBlockInvocation(const char *event,
                                      const GuestBlockContext &context,
                                      const u64 *hostArguments,
                                      u64 result = 0) {
    if(!GuestBlockTraceEnabled()) return;
    const u64 sequence = GuestBlockTraceSequence.fetch_add(
        1, std::memory_order_relaxed);
    NSOperationQueue *operationQueue = NSOperationQueue.currentQueue;
    const char *queueLabel = dispatch_queue_get_label(
        DISPATCH_CURRENT_QUEUE_LABEL);
    fprintf(stderr,
        "LC32 block[%llu]: %s guest=0x%08x invoke=0x%08x "
        "signature=%s registered=%d thread=%p main=%d "
        "dispatch=%s operationQueue=%p operationMain=%d",
        (unsigned long long)sequence, event, context.block,
        context.literal.invoke, context.encoding,
        Dynarmic_guest_thread_is_registered(), (void *)pthread_self(),
        pthread_main_np(), queueLabel ?: "", operationQueue,
        operationQueue != nil &&
            operationQueue == NSOperationQueue.mainQueue);
    if(hostArguments) {
        fputs(" args=", stderr);
        for(size_t index = 0;
                index < context.signature.hostArgumentSlots; index++) {
            fprintf(stderr, "%s0x%016llx", index ? "," : "",
                    (unsigned long long)hostArguments[index]);
        }
    }
    if(!strcmp(event, "return")) {
        fprintf(stderr, " result=0x%016llx", (unsigned long long)result);
    }
    fputc('\n', stderr);
    fflush(stderr);
}

static bool ReadCString(u32 address, char *output, size_t capacity) {
    if(!address || !output || capacity < 2) return false;
    for(size_t index = 0; index + 1 < capacity; index++) {
        if(Dynarmic_mem_1read(address + (u32)index, 1,
                output + index) != 0) {
            output[0] = '\0';
            return false;
        }
        if(output[index] == '\0') return true;
    }
    output[capacity - 1] = '\0';
    return false;
}

static void SkipQualifiers(const char *&cursor) {
    while(*cursor && strchr("rnNoORVA", *cursor)) cursor++;
}

static void SkipOffset(const char *&cursor) {
    while(*cursor >= '0' && *cursor <= '9') cursor++;
}

static bool ConsumeObjectType(const char *&cursor, bool requireBlock) {
    SkipQualifiers(cursor);
    if(*cursor++ != '@') return false;
    if(requireBlock) {
        if(*cursor++ != '?') return false;
    } else {
        if(*cursor == '?') cursor++;
        if(*cursor == '"') {
            cursor++;
            while(*cursor && *cursor != '"') {
                if(*cursor == '\\' && cursor[1]) cursor++;
                cursor++;
            }
            if(*cursor++ != '"') return false;
        }
    }
    return true;
}

static bool ConsumeOpaqueCFObjectPointer(const char *&cursor) {
    if(*cursor != '{') return false;
    const char *nameStart = cursor + 1;
    const char *nameEnd = nameStart;
    while(*nameEnd && *nameEnd != '=' && *nameEnd != '}') nameEnd++;
    const size_t nameLength = static_cast<size_t>(nameEnd - nameStart);
    if(nameLength == 0 || *nameEnd == '\0') return false;

    bool known = false;
    static constexpr const char *ExactNames[] = {
        "CGColor",
        "CGContext",
        "CGImage",
        "opaqueCMSampleBuffer",
        "opaqueCMFormatDescription",
    };
    for(const char *exact : ExactNames) {
        if(strlen(exact) == nameLength &&
           strncmp(nameStart, exact, nameLength) == 0) {
            known = true;
            break;
        }
    }
    if(!known) {
        static constexpr const char *Prefixes[] = {
            "__C3D", "__CF", "__CLClient", "__CN", "__CT", "__CV",
            "__IOHID", "__IOSurface", "__SC", "__Sec",
        };
        for(const char *prefix : Prefixes) {
            const size_t prefixLength = strlen(prefix);
            if(nameLength >= prefixLength &&
               strncmp(nameStart, prefix, prefixLength) == 0) {
                known = true;
                break;
            }
        }
    }
    if(!known) return false;

    int depth = 0;
    const char *scan = cursor;
    do {
        if(*scan == '{') {
            depth++;
            scan++;
        } else if(*scan == '}') {
            depth--;
            scan++;
        } else if(*scan == '"') {
            scan++;
            while(*scan && *scan != '"') {
                if(*scan == '\\' && scan[1]) scan++;
                scan++;
            }
            if(*scan != '"') return false;
            scan++;
        } else if(!*scan) {
            return false;
        } else {
            scan++;
        }
    } while(depth > 0);
    cursor = scan;
    return true;
}

static bool ConsumeStructWithNameAndFields(const char *&cursor,
                                           const char *const *names,
                                           size_t nameCount,
                                           const char *expectedFieldTypes) {
    if(*cursor != '{') return false;
    const char *nameStart = cursor + 1;
    const char *nameEnd = nameStart;
    while(*nameEnd && *nameEnd != '=' && *nameEnd != '}') nameEnd++;
    if(*nameEnd != '=') return false;
    const size_t nameLength = static_cast<size_t>(nameEnd - nameStart);
    bool nameMatched = false;
    for(size_t i = 0; i < nameCount; ++i) {
        if(strlen(names[i]) == nameLength &&
           strncmp(nameStart, names[i], nameLength) == 0) {
            nameMatched = true;
            break;
        }
    }
    if(!nameMatched) return false;

    // Walk balanced braces while collecting flat primitive field type codes,
    // skipping quoted field names ("origin", "value", ...).
    char collected[16] = {};
    size_t fieldCount = 0;
    int depth = 0;
    const char *scan = nameEnd + 1;
    depth = 1;
    while(*scan && depth > 0) {
        if(*scan == '"') {
            scan++;
            while(*scan && *scan != '"') {
                if(*scan == '\\' && scan[1]) scan++;
                scan++;
            }
            if(*scan != '"') return false;
            scan++;
        } else if(*scan == '{') {
            depth++;
            scan++;
            while(*scan && *scan != '=' && *scan != '}') scan++;
            if(*scan == '=') scan++;
        } else if(*scan == '}') {
            depth--;
            scan++;
        } else if(strchr("fdqiIQ", *scan)) {
            if(fieldCount >= sizeof(collected) - 1) return false;
            collected[fieldCount++] = *scan++;
        } else {
            return false;
        }
    }
    if(depth != 0) return false;
    collected[fieldCount] = '\0';
    if(strcmp(collected, expectedFieldTypes) != 0) return false;
    cursor = scan;
    return true;
}

static bool ConsumeRangeType(const char *&cursor) {
    static constexpr const char *NSNames[] = {"_NSRange", "NSRange"};
    static constexpr const char *CFNames[] = {"_CFRange", "CFRange"};
    return ConsumeStructWithNameAndFields(cursor, NSNames, 2, "II") ||
           ConsumeStructWithNameAndFields(cursor, NSNames, 2, "QQ") ||
           ConsumeStructWithNameAndFields(cursor, CFNames, 2, "ll") ||
           ConsumeStructWithNameAndFields(cursor, CFNames, 2, "qq");
}

static bool ConsumeCGPointType(const char *&cursor) {
    static constexpr const char *Names[] = {"CGPoint", "_CGPoint"};
    return ConsumeStructWithNameAndFields(cursor, Names, 2, "dd") ||
           ConsumeStructWithNameAndFields(cursor, Names, 2, "ff");
}

static bool ConsumeCGSizeType(const char *&cursor) {
    static constexpr const char *Names[] = {"CGSize", "_CGSize"};
    return ConsumeStructWithNameAndFields(cursor, Names, 2, "dd") ||
           ConsumeStructWithNameAndFields(cursor, Names, 2, "ff");
}

static bool ConsumeCGRectType(const char *&cursor) {
    static constexpr const char *Names[] = {"CGRect", "_CGRect"};
    return ConsumeStructWithNameAndFields(cursor, Names, 2, "dddd") ||
           ConsumeStructWithNameAndFields(cursor, Names, 2, "ffff");
}

static bool ConsumeCGAffineTransformType(const char *&cursor) {
    static constexpr const char *Names[] = {
        "CGAffineTransform", "_CGAffineTransform"
    };
    return ConsumeStructWithNameAndFields(cursor, Names, 2, "dddddd") ||
           ConsumeStructWithNameAndFields(cursor, Names, 2, "ffffff");
}

static bool ConsumeUIEdgeInsetsType(const char *&cursor) {
    static constexpr const char *Names[] = {"UIEdgeInsets", "_UIEdgeInsets"};
    return ConsumeStructWithNameAndFields(cursor, Names, 2, "dddd") ||
           ConsumeStructWithNameAndFields(cursor, Names, 2, "ffff");
}

static bool ConsumeCMTimeType(const char *&cursor) {
    static constexpr const char *Names[] = {"?", "CMTime", "_CMTime"};
    return ConsumeStructWithNameAndFields(cursor, Names, 3, "qiIq");
}

static bool ConsumeValueType(const char *&cursor, bool allowVoid,
                             BlockValueKind &kind) {
    SkipQualifiers(cursor);
    switch(*cursor) {
        case 'v':
            if(!allowVoid) return false;
            kind = BlockValueKind::Void;
            cursor++;
            return true;
        case '@':
        case '#':
            if(*cursor == '#') {
                cursor++;
            } else if(!ConsumeObjectType(cursor, false)) {
                return false;
            }
            kind = BlockValueKind::Object;
            return true;
        case 'B':
        case 'c':
            kind = BlockValueKind::SignedChar;
            cursor++;
            return true;
        case 'i':
        case 'l':
        case 's':
            kind = BlockValueKind::Signed32;
            cursor++;
            return true;
        case 'C':
        case 'I':
        case 'L':
        case 'S':
            kind = BlockValueKind::Unsigned32;
            cursor++;
            return true;
        case 'q':
            kind = BlockValueKind::Signed64;
            cursor++;
            return true;
        case 'Q':
            kind = BlockValueKind::Unsigned64;
            cursor++;
            return true;
        case 'f':
            kind = BlockValueKind::Float;
            cursor++;
            return true;
        case 'd':
            kind = BlockValueKind::Double;
            cursor++;
            return true;
        case '*':
            kind = BlockValueKind::CharPointer;
            cursor++;
            return true;
        case '^': {
            cursor++;
            SkipQualifiers(cursor);
            switch(*cursor) {
                case 'B':
                case 'c':
                case 'C':
                    cursor++;
                    kind = BlockValueKind::CharPointer;
                    return true;
                case 'i':
                case 'l':
                    // Apple's ObjC type encoding defines 'l'/'L' as 32-bit on
                    // both ILP32 and LP64 targets; 'q'/'Q' represent 64-bit.
                    cursor++;
                    kind = BlockValueKind::Signed32Pointer;
                    return true;
                case 'I':
                case 'L':
                    cursor++;
                    kind = BlockValueKind::Unsigned32Pointer;
                    return true;
                case 'q':
                    cursor++;
                    kind = BlockValueKind::Signed64Pointer;
                    return true;
                case 'Q':
                    cursor++;
                    kind = BlockValueKind::Unsigned64Pointer;
                    return true;
                case '@':
                    if(!ConsumeObjectType(cursor, false)) {
                        return false;
                    }
                    kind = BlockValueKind::ObjectPointer;
                    return true;
                case '{':
                    if(!ConsumeOpaqueCFObjectPointer(cursor)) {
                        return false;
                    }
                    kind = BlockValueKind::Object;
                    return true;
                default:
                    return false;
            }
        }
        case '{':
            if(ConsumeRangeType(cursor)) {
                kind = BlockValueKind::Range;
                return true;
            }
            if(ConsumeCMTimeType(cursor)) {
                kind = BlockValueKind::CMTime;
                return true;
            }
            if(ConsumeCGPointType(cursor)) {
                kind = BlockValueKind::CGPoint;
                return true;
            }
            if(ConsumeCGSizeType(cursor)) {
                kind = BlockValueKind::CGSize;
                return true;
            }
            if(ConsumeCGRectType(cursor)) {
                kind = BlockValueKind::CGRect;
                return true;
            }
            if(ConsumeCGAffineTransformType(cursor)) {
                kind = BlockValueKind::CGAffineTransform;
                return true;
            }
            if(ConsumeUIEdgeInsetsType(cursor)) {
                kind = BlockValueKind::UIEdgeInsets;
                return true;
            }
            return false;
        default:
            return false;
    }
}

static bool ParseBlockSignature(const char *encoding,
                                BlockSignature &signature) {
    const char *cursor = encoding;
    if(!ConsumeValueType(cursor, true, signature.result)) return false;
    if(signature.result == BlockValueKind::Range ||
       IsPointerValueKind(signature.result)) {
        return false;
    }
    SkipOffset(cursor);
    if(!ConsumeObjectType(cursor, true)) return false;
    SkipOffset(cursor);

    while(*cursor) {
        if(signature.argumentCount == MaxLogicalArguments) return false;
        BlockValueKind kind;
        if(!ConsumeValueType(cursor, false, kind)) return false;
        signature.arguments[signature.argumentCount++] = kind;
        signature.hostArgumentSlots +=
            kind == BlockValueKind::Range ? 2 : 1;
        if(signature.hostArgumentSlots > MaxHostArgumentSlots) return false;
        SkipOffset(cursor);
    }
    return true;
}

static id HostObjectForGuestResult(u32 guestObject);

class GuestPointerStorage {
public:
    GuestPointerStorage() {
        originalStackPointer = threadHandle.jit->Regs()[Reg::SP];
    }

    ~GuestPointerStorage() {
        std::array<u64, MaxLogicalArguments> rawValues = {};
        std::array<bool, MaxLogicalArguments> readOk = {};
        for(size_t index = 0; index < count; index++) {
            const Entry &entry = entries[index];
            switch(entry.kind) {
                case BlockValueKind::CharPointer: {
                    char value = 0;
                    if(Dynarmic_mem_1read(entry.guestPointer,
                            sizeof(value), &value) == 0) {
                        rawValues[index] = static_cast<uint8_t>(value);
                        readOk[index] = true;
                    }
                    break;
                }
                case BlockValueKind::ObjectPointer:
                case BlockValueKind::Signed32Pointer:
                case BlockValueKind::Unsigned32Pointer: {
                    u32 value = 0;
                    if(Dynarmic_mem_1read(entry.guestPointer,
                            sizeof(value),
                            reinterpret_cast<char *>(&value)) == 0) {
                        rawValues[index] = value;
                        readOk[index] = true;
                    }
                    break;
                }
                case BlockValueKind::Signed64Pointer:
                case BlockValueKind::Unsigned64Pointer: {
                    u64 value = 0;
                    if(Dynarmic_mem_1read(entry.guestPointer,
                            sizeof(value),
                            reinterpret_cast<char *>(&value)) == 0) {
                        rawValues[index] = value;
                        readOk[index] = true;
                    }
                    break;
                }
                default:
                    break;
            }
        }
        // Restore guest SP before calling back into guest host_self helpers.
        threadHandle.jit->Regs()[Reg::SP] = originalStackPointer;

        for(size_t index = 0; index < count; index++) {
            if(!readOk[index]) continue;
            const Entry &entry = entries[index];
            switch(entry.kind) {
                case BlockValueKind::CharPointer:
                    *static_cast<char *>(entry.hostPointer) =
                        static_cast<char>(rawValues[index]);
                    break;
                case BlockValueKind::Signed32Pointer:
                case BlockValueKind::Unsigned32Pointer: {
                    const u32 value = static_cast<u32>(rawValues[index]);
                    memcpy(entry.hostPointer, &value, sizeof(value));
                    break;
                }
                case BlockValueKind::Signed64Pointer:
                case BlockValueKind::Unsigned64Pointer: {
                    const u64 value = rawValues[index];
                    memcpy(entry.hostPointer, &value, sizeof(value));
                    break;
                }
                case BlockValueKind::ObjectPointer: {
                    const u32 outGuestObject =
                        static_cast<u32>(rawValues[index]);
                    if(outGuestObject == 0) {
                        *static_cast<id *>(entry.hostPointer) = nil;
                    } else if(outGuestObject != entry.initialGuestObject) {
                        id outHostObject =
                            HostObjectForGuestResult(outGuestObject);
                        *static_cast<id *>(entry.hostPointer) =
                            objc_autorelease(objc_retain(outHostObject));
                    }
                    break;
                }
                default:
                    break;
            }
        }
    }

    bool AllocateReturnBuffer(u32 size, u32 &guestPointer) {
        if(!size || (size % sizeof(u64)) != 0) return false;
        u32 &stackPointer = threadHandle.jit->Regs()[Reg::SP];
        stackPointer -= size;
        std::array<char, sizeof(LC32CMTime24)> zeros = {};
        if(size > zeros.size() ||
           Dynarmic_mem_1write(stackPointer, size, zeros.data()) != 0) {
            return false;
        }
        guestPointer = stackPointer;
        return true;
    }

    bool Add(BlockValueKind kind, void *hostPointer, u32 &guestPointer) {
        if(!hostPointer) {
            guestPointer = 0;
            return true;
        }
        if(count == entries.size()) return false;

        u32 &stackPointer = threadHandle.jit->Regs()[Reg::SP];
        stackPointer -= sizeof(u64);
        u32 initialGuestObject = 0;
        switch(kind) {
            case BlockValueKind::CharPointer: {
                const char value = *static_cast<char *>(hostPointer);
                if(Dynarmic_mem_1write(stackPointer, sizeof(value),
                        const_cast<char *>(&value)) != 0) {
                    return false;
                }
                break;
            }
            case BlockValueKind::Signed32Pointer:
            case BlockValueKind::Unsigned32Pointer: {
                u32 value = 0;
                memcpy(&value, hostPointer, sizeof(value));
                if(Dynarmic_mem_1write(stackPointer, sizeof(value),
                        reinterpret_cast<char *>(&value)) != 0) {
                    return false;
                }
                break;
            }
            case BlockValueKind::Signed64Pointer:
            case BlockValueKind::Unsigned64Pointer: {
                u64 value = 0;
                memcpy(&value, hostPointer, sizeof(value));
                if(Dynarmic_mem_1write(stackPointer, sizeof(value),
                        reinterpret_cast<char *>(&value)) != 0) {
                    return false;
                }
                break;
            }
            case BlockValueKind::ObjectPointer: {
                id inObject = *static_cast<id *>(hostPointer);
                initialGuestObject = inObject ? [inObject guest_self] : 0;
                if(Dynarmic_mem_1write(stackPointer,
                        sizeof(initialGuestObject),
                        reinterpret_cast<char *>(&initialGuestObject)) != 0) {
                    return false;
                }
                break;
            }
            default:
                return false;
        }
        entries[count++] = {kind, hostPointer, stackPointer,
            initialGuestObject};
        guestPointer = stackPointer;
        return true;
    }

private:
    struct Entry {
        BlockValueKind kind = BlockValueKind::Void;
        void *hostPointer = nullptr;
        u32 guestPointer = 0;
        u32 initialGuestObject = 0;
    };

    u32 originalStackPointer = 0;
    std::array<Entry, MaxLogicalArguments> entries = {};
    size_t count = 0;
};

static id HostObjectForGuestResult(u32 guestObject) {
    if(!guestObject) return nil;
    const u32 selector = guest_sel_registerName("host_self");
    if(!selector) return nil;
    u32 arguments[] = {guestObject, selector};
    return reinterpret_cast<id>(static_cast<uintptr_t>(
        guest_objc_msgSend(2, arguments)));
}

static u64 NormalizeGuestResult(BlockValueKind kind, u64 result) {
    switch(kind) {
        case BlockValueKind::Void:
            return 0;
        case BlockValueKind::Object:
            return reinterpret_cast<u64>(objc_autorelease(objc_retain(
                HostObjectForGuestResult(static_cast<u32>(result)))));
        case BlockValueKind::SignedChar:
            return static_cast<u64>(static_cast<int64_t>(
                static_cast<int8_t>(result)));
        case BlockValueKind::Signed32:
            return static_cast<u64>(static_cast<int64_t>(
                static_cast<int32_t>(result)));
        case BlockValueKind::Unsigned32:
        case BlockValueKind::Float:
            return static_cast<u32>(result);
        case BlockValueKind::Signed64:
        case BlockValueKind::Unsigned64:
        case BlockValueKind::Double:
            return result;
        case BlockValueKind::CMTime:
        case BlockValueKind::CGPoint:
        case BlockValueKind::CGSize:
        case BlockValueKind::CGRect:
        case BlockValueKind::CGAffineTransform:
        case BlockValueKind::UIEdgeInsets:
        case BlockValueKind::Range:
        case BlockValueKind::CharPointer:
        case BlockValueKind::ObjectPointer:
        case BlockValueKind::Signed32Pointer:
        case BlockValueKind::Unsigned32Pointer:
        case BlockValueKind::Signed64Pointer:
        case BlockValueKind::Unsigned64Pointer:
            return 0;
    }
}

static bool NarrowRangeElement(u64 value, bool location, u32 &result) {
    if(location && value == UINT64_MAX) {
        result = UINT32_MAX;
        return true;
    }
    if(value > UINT32_MAX) return false;
    result = static_cast<u32>(value);
    return true;
}

struct TypedCallbackCompletion {
    LC32GuestBlockCallbackDescriptor expected = {};
    LC32GuestBlockCallbackDescriptor completed = {};
    bool received = false;
    bool retainedObjectResult = false;
    std::array<bool, MaxLogicalArguments> retainedObjectArguments = {};
    std::array<std::array<u8, 24>, LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS>
        argumentPayloads = {};
    std::array<u32, LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS>
        argumentPayloadSizes = {};
    std::array<u8, 24> resultPayload = {};
    u32 resultPayloadSize = 0;
};

static std::mutex TypedCallbackCompletionMutex;
static std::unordered_map<u64, TypedCallbackCompletion *>
    TypedCallbackCompletions;
static std::atomic<u64> NextTypedCallbackToken{1};

class TypedCallbackRegistration {
public:
    explicit TypedCallbackRegistration(TypedCallbackCompletion &completion)
        : completion(completion) {
        do {
            token = NextTypedCallbackToken.fetch_add(
                1, std::memory_order_relaxed);
        } while(token == 0);
        std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
        TypedCallbackCompletions[token] = &completion;
    }

    ~TypedCallbackRegistration() {
        id retainedResult = nil;
        std::array<id, MaxLogicalArguments> retainedArguments = {};
        {
            std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
            TypedCallbackCompletions.erase(token);
            if(completion.retainedObjectResult) {
                retainedResult = reinterpret_cast<id>(
                    static_cast<uintptr_t>(completion.completed.result));
                completion.retainedObjectResult = false;
            }
            for(size_t index = 0; index < MaxLogicalArguments; index++) {
                if(completion.retainedObjectArguments[index]) {
                    retainedArguments[index] = reinterpret_cast<id>(
                        static_cast<uintptr_t>(
                            completion.completed.arguments[index].value));
                    completion.retainedObjectArguments[index] = false;
                }
            }
        }
        objc_release(retainedResult);
        for(id object : retainedArguments) {
            if(object) objc_release(object);
        }
    }

    u64 Token() const { return token; }

    bool CopyCompleted(LC32GuestBlockCallbackDescriptor &descriptor) {
        std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
        if(!completion.received) return false;
        descriptor = completion.completed;
        return true;
    }

    bool CopyResultPayload(void *dest, size_t size) {
        std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
        if(!completion.received || completion.resultPayloadSize != size) {
            return false;
        }
        memcpy(dest, completion.resultPayload.data(), size);
        return true;
    }

    id TakeObjectResult() {
        std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
        if(!completion.retainedObjectResult) return nil;
        completion.retainedObjectResult = false;
        return reinterpret_cast<id>(static_cast<uintptr_t>(
            completion.completed.result));
    }

    id TakeObjectArgument(size_t index) {
        std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
        if(index >= MaxLogicalArguments ||
           !completion.retainedObjectArguments[index]) {
            return nil;
        }
        completion.retainedObjectArguments[index] = false;
        return reinterpret_cast<id>(static_cast<uintptr_t>(
            completion.completed.arguments[index].value));
    }

private:
    TypedCallbackCompletion &completion;
    u64 token = 0;
};

static bool SameCallbackShape(
        const LC32GuestBlockCallbackDescriptor &expected,
        const LC32GuestBlockCallbackDescriptor &completed) {
    if(completed.kind != LC32GuestBlockCallbackKindInvoke ||
       completed.identifier != expected.identifier ||
       completed.guestBlock != expected.guestBlock ||
       completed.guestInvoke != expected.guestInvoke ||
       completed.argumentCount != expected.argumentCount ||
       completed.resultKind != expected.resultKind ||
       completed.completionToken != expected.completionToken) {
        return false;
    }
    for(size_t index = 0; index < expected.argumentCount; index++) {
        const LC32GuestBlockCallbackArgument &input =
            expected.arguments[index];
        const LC32GuestBlockCallbackArgument &output =
            completed.arguments[index];
        if(output.kind != input.kind || output.reserved != 0) return false;
        const bool isMutablePointer =
            input.kind == LC32GuestBlockValueCharPointer ||
            input.kind == LC32GuestBlockValueObjectPointer;
        if(!isMutablePointer &&
           (output.value != input.value || output.value2 != input.value2)) {
            return false;
        }
        if(isMutablePointer &&
           (output.value2 != input.value2 ||
            (!input.value2 && output.value != 0))) {
            return false;
        }
    }
    return true;
}

static u32 CompleteTypedGuestBlock(u32 guestDescriptor) {
    LC32GuestBlockCallbackDescriptor completed = {};
    if(!guestDescriptor || Dynarmic_mem_1read(
            guestDescriptor, sizeof(completed),
            reinterpret_cast<char *>(&completed)) != 0 ||
       !completed.completionToken) {
        return 0;
    }

    std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
    auto iterator = TypedCallbackCompletions.find(
        completed.completionToken);
    if(iterator == TypedCallbackCompletions.end()) return 0;

    TypedCallbackCompletion &completion = *iterator->second;
    LC32GuestBlockCallbackDescriptor expected = completion.expected;
    expected.identifier = completed.identifier;
    if(!SameCallbackShape(expected, completed)) {
        fprintf(stderr,
            "LC32: rejecting malformed typed callback completion 0x%llx\n",
            completed.completionToken);
        return 0;
    }

    if(completed.resultKind == LC32GuestBlockValueObject &&
       completed.result) {
        objc_retain(reinterpret_cast<id>(static_cast<uintptr_t>(
            completed.result)));
        completion.retainedObjectResult = true;
    }
    for(size_t index = 0; index < completed.argumentCount; index++) {
        const LC32GuestBlockCallbackArgument &argument =
            completed.arguments[index];
        if(argument.kind == LC32GuestBlockValueObjectPointer &&
           argument.value2 && argument.value) {
            objc_retain(reinterpret_cast<id>(static_cast<uintptr_t>(
                argument.value)));
            completion.retainedObjectArguments[index] = true;
        }
    }
    completion.completed = completed;
    completion.received = true;
    return 1;
}

static u64 InvokeGuestBlockDirect(const GuestBlockContext &context,
                                  const u64 *hostArguments,
                                  LC32CMTime24 *structResult = nullptr) {
    std::array<u32, MaxGuestArgumentWords> guestArguments = {};
    size_t guestWordCount = 0;
    size_t hostSlot = 0;
    GuestPointerStorage pointerStorage;
    const bool returnsCMTime =
        context.signature.result == BlockValueKind::CMTime;
    u32 sretGuestPointer = 0;
    if(returnsCMTime) {
        // On Darwin ARM32, 24-byte non-HFA struct returns use a hidden sret
        // pointer in r0, shifting the block pointer to r1.
        if(!pointerStorage.AllocateReturnBuffer(
                sizeof(LC32CMTime24), sretGuestPointer)) {
            return 0;
        }
        guestArguments[guestWordCount++] = sretGuestPointer;
    }
    guestArguments[guestWordCount++] = context.block;

    for(size_t index = 0; index < context.signature.argumentCount; index++) {
        const BlockValueKind kind = context.signature.arguments[index];
        // Darwin ARM32 softfp aligns 64-bit scalars/doubles/CMTime to 4 bytes
        // and passes them consecutively across r0-r3 and the stack.
        if(kind == BlockValueKind::Signed64 ||
           kind == BlockValueKind::Unsigned64 ||
           kind == BlockValueKind::Double) {
            if(guestWordCount + 2 > guestArguments.size()) return 0;
            const u64 value = hostArguments[hostSlot++];
            guestArguments[guestWordCount++] = static_cast<u32>(value);
            guestArguments[guestWordCount++] = static_cast<u32>(value >> 32);
            continue;
        }
        if(kind == BlockValueKind::CMTime) {
            constexpr size_t timeWords = sizeof(LC32CMTime24) / sizeof(u32);
            if(guestWordCount + timeWords > guestArguments.size()) return 0;
            const LC32CMTime24 *timeValue = reinterpret_cast<const LC32CMTime24 *>(
                static_cast<uintptr_t>(hostArguments[hostSlot++]));
            if(!timeValue) return 0;
            memcpy(&guestArguments[guestWordCount], timeValue,
                   sizeof(LC32CMTime24));
            guestWordCount += timeWords;
            continue;
        }
        if(kind == BlockValueKind::CGPoint) {
            if(guestWordCount + 2 > guestArguments.size()) return 0;
            const auto *v = reinterpret_cast<const LC32CGPoint64 *>(
                static_cast<uintptr_t>(hostArguments[hostSlot++]));
            if(!v) return 0;
            const LC32CGPoint32 narrowed = {
                static_cast<float>(v->x), static_cast<float>(v->y)
            };
            memcpy(&guestArguments[guestWordCount], &narrowed, sizeof(narrowed));
            guestWordCount += 2;
            continue;
        }
        if(kind == BlockValueKind::CGSize) {
            if(guestWordCount + 2 > guestArguments.size()) return 0;
            const auto *v = reinterpret_cast<const LC32CGSize64 *>(
                static_cast<uintptr_t>(hostArguments[hostSlot++]));
            if(!v) return 0;
            const LC32CGSize32 narrowed = {
                static_cast<float>(v->width), static_cast<float>(v->height)
            };
            memcpy(&guestArguments[guestWordCount], &narrowed, sizeof(narrowed));
            guestWordCount += 2;
            continue;
        }
        if(kind == BlockValueKind::CGRect) {
            if(guestWordCount + 4 > guestArguments.size()) return 0;
            const auto *v = reinterpret_cast<const LC32CGRect64 *>(
                static_cast<uintptr_t>(hostArguments[hostSlot++]));
            if(!v) return 0;
            const LC32CGRect32 narrowed = {
                {static_cast<float>(v->origin.x), static_cast<float>(v->origin.y)},
                {static_cast<float>(v->size.width), static_cast<float>(v->size.height)},
            };
            memcpy(&guestArguments[guestWordCount], &narrowed, sizeof(narrowed));
            guestWordCount += 4;
            continue;
        }
        if(kind == BlockValueKind::CGAffineTransform) {
            if(guestWordCount + 6 > guestArguments.size()) return 0;
            const auto *v = reinterpret_cast<const LC32CGAffineTransform64 *>(
                static_cast<uintptr_t>(hostArguments[hostSlot++]));
            if(!v) return 0;
            const LC32CGAffineTransform32 narrowed = {
                static_cast<float>(v->a), static_cast<float>(v->b),
                static_cast<float>(v->c), static_cast<float>(v->d),
                static_cast<float>(v->tx), static_cast<float>(v->ty),
            };
            memcpy(&guestArguments[guestWordCount], &narrowed, sizeof(narrowed));
            guestWordCount += 6;
            continue;
        }
        if(kind == BlockValueKind::UIEdgeInsets) {
            if(guestWordCount + 4 > guestArguments.size()) return 0;
            const auto *v = reinterpret_cast<const LC32UIEdgeInsets64 *>(
                static_cast<uintptr_t>(hostArguments[hostSlot++]));
            if(!v) return 0;
            const LC32UIEdgeInsets32 narrowed = {
                static_cast<float>(v->top), static_cast<float>(v->left),
                static_cast<float>(v->bottom), static_cast<float>(v->right),
            };
            memcpy(&guestArguments[guestWordCount], &narrowed, sizeof(narrowed));
            guestWordCount += 4;
            continue;
        }
        if(kind == BlockValueKind::Range) {
            if(guestWordCount + 2 > guestArguments.size()) return 0;
            u32 location = 0;
            u32 length = 0;
            if(!NarrowRangeElement(hostArguments[hostSlot++], true,
                    location) ||
               !NarrowRangeElement(hostArguments[hostSlot++], false,
                    length)) {
                fprintf(stderr,
                    "LC32: NSRange argument of guest block 0x%x does not "
                    "fit ARM32\n", context.block);
                return 0;
            }
            guestArguments[guestWordCount++] = location;
            guestArguments[guestWordCount++] = length;
            continue;
        }
        if(guestWordCount == guestArguments.size()) return 0;

        u32 value = 0;
        switch(kind) {
            case BlockValueKind::Object: {
                id object = reinterpret_cast<id>(static_cast<uintptr_t>(
                    hostArguments[hostSlot++]));
                value = object ? [object guest_self] : 0;
                break;
            }
            case BlockValueKind::SignedChar:
            case BlockValueKind::Signed32:
            case BlockValueKind::Unsigned32:
            case BlockValueKind::Float:
                value = static_cast<u32>(hostArguments[hostSlot++]);
                break;
            case BlockValueKind::CharPointer:
            case BlockValueKind::ObjectPointer:
            case BlockValueKind::Signed32Pointer:
            case BlockValueKind::Unsigned32Pointer:
            case BlockValueKind::Signed64Pointer:
            case BlockValueKind::Unsigned64Pointer: {
                void *hostPointer = reinterpret_cast<void *>(
                    static_cast<uintptr_t>(hostArguments[hostSlot++]));
                if(!pointerStorage.Add(kind, hostPointer, value)) return 0;
                break;
            }
            default:
                return 0;
        }
        guestArguments[guestWordCount++] = value;
    }

    const bool returns64 =
        context.signature.result == BlockValueKind::Signed64 ||
        context.signature.result == BlockValueKind::Unsigned64 ||
        context.signature.result == BlockValueKind::Double;
    const u64 result = LC32InvokeGuestC(
        context.literal.invoke, returns64,
        static_cast<int>(guestWordCount), guestArguments.data());
    if(returnsCMTime) {
        if(structResult) {
            LC32CMTime24 value = {};
            if(Dynarmic_mem_1read(sretGuestPointer, sizeof(value),
                    reinterpret_cast<char *>(&value)) == 0) {
                *structResult = value;
            }
        }
        return 0;
    }
    return NormalizeGuestResult(context.signature.result, result);
}

static u64 InvokeGuestBlock(const GuestBlockContext &context,
                            const u64 *hostArguments,
                            LC32CMTime24 *structResult = nullptr) {
    TraceGuestBlockInvocation("invoke", context, hostArguments);
    if(Dynarmic_guest_thread_is_registered()) {
        const u64 result = InvokeGuestBlockDirect(
            context, hostArguments, structResult);
        TraceGuestBlockInvocation("return", context, nullptr, result);
        return result;
    }

    if(IsHostOnlyValueKind(context.signature.result) ||
       context.signature.argumentCount > LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS) {
        fprintf(stderr,
            "LC32: guest block 0x%x with host-direct-only signature %s "
            "(%zu args) cannot execute on an unregistered host thread\n",
            context.block, context.encoding, context.signature.argumentCount);
        return 0;
    }

    TypedCallbackCompletion completion;
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindInvoke;
    descriptor.guestBlock = context.block;
    descriptor.guestInvoke = context.literal.invoke;
    descriptor.argumentCount =
        static_cast<uint32_t>(context.signature.argumentCount);
    descriptor.resultKind = static_cast<uint32_t>(context.signature.result);

    std::array<u64, MaxLogicalArguments> initialObjectPointerValues = {};
    size_t hostSlot = 0;
    for(size_t index = 0; index < context.signature.argumentCount; index++) {
        const BlockValueKind kind = context.signature.arguments[index];
        if(IsHostOnlyValueKind(kind)) {
            fprintf(stderr,
                "LC32: guest block 0x%x with host-direct-only signature %s "
                "cannot execute on an unregistered host thread\n",
                context.block, context.encoding);
            return 0;
        }
        LC32GuestBlockCallbackArgument &argument =
            descriptor.arguments[index];
        argument.kind = static_cast<uint32_t>(kind);
        if(kind == BlockValueKind::Range) {
            u32 location = 0;
            u32 length = 0;
            if(!NarrowRangeElement(hostArguments[hostSlot++], true,
                    location) ||
               !NarrowRangeElement(hostArguments[hostSlot++], false,
                    length)) {
                fprintf(stderr,
                    "LC32: NSRange argument of guest block 0x%x does not "
                    "fit ARM32\n", context.block);
                return 0;
            }
            argument.value = location;
            argument.value2 = length;
            continue;
        }

        const u64 value = hostArguments[hostSlot++];
        if(kind == BlockValueKind::Object) {
            argument.value = value;
        } else if(kind == BlockValueKind::CharPointer) {
            char *pointer = reinterpret_cast<char *>(
                static_cast<uintptr_t>(value));
            argument.value = pointer ? static_cast<uint8_t>(*pointer) : 0;
            argument.value2 = pointer != nullptr;
        } else if(kind == BlockValueKind::ObjectPointer) {
            id *pointer = reinterpret_cast<id *>(
                static_cast<uintptr_t>(value));
            const u64 initialValue = pointer
                ? reinterpret_cast<uintptr_t>(*pointer)
                : 0;
            initialObjectPointerValues[index] = initialValue;
            argument.value = initialValue;
            argument.value2 = pointer != nullptr;
        } else if(kind == BlockValueKind::CGPoint) {
            const auto *v = reinterpret_cast<const LC32CGPoint64 *>(
                static_cast<uintptr_t>(value));
            if(!v) return 0;
            const LC32CGPoint32 narrowed = {
                static_cast<float>(v->x), static_cast<float>(v->y)
            };
            memcpy(&argument.value, &narrowed, sizeof(narrowed));
        } else if(kind == BlockValueKind::CGSize) {
            const auto *v = reinterpret_cast<const LC32CGSize64 *>(
                static_cast<uintptr_t>(value));
            if(!v) return 0;
            const LC32CGSize32 narrowed = {
                static_cast<float>(v->width), static_cast<float>(v->height)
            };
            memcpy(&argument.value, &narrowed, sizeof(narrowed));
        } else if(kind == BlockValueKind::CGRect) {
            const auto *v = reinterpret_cast<const LC32CGRect64 *>(
                static_cast<uintptr_t>(value));
            if(!v) return 0;
            const LC32CGRect32 narrowed = {
                {static_cast<float>(v->origin.x), static_cast<float>(v->origin.y)},
                {static_cast<float>(v->size.width), static_cast<float>(v->size.height)},
            };
            memcpy(&argument.value, &narrowed.origin, sizeof(narrowed.origin));
            memcpy(&argument.value2, &narrowed.size, sizeof(narrowed.size));
        } else if(kind == BlockValueKind::UIEdgeInsets) {
            const auto *v = reinterpret_cast<const LC32UIEdgeInsets64 *>(
                static_cast<uintptr_t>(value));
            if(!v) return 0;
            const LC32UIEdgeInsets32 narrowed = {
                static_cast<float>(v->top), static_cast<float>(v->left),
                static_cast<float>(v->bottom), static_cast<float>(v->right),
            };
            memcpy(&argument.value, &narrowed.top, sizeof(float) * 2);
            memcpy(&argument.value2, &narrowed.bottom, sizeof(float) * 2);
        } else if(kind == BlockValueKind::CMTime) {
            const LC32CMTime24 *timeValue =
                reinterpret_cast<const LC32CMTime24 *>(
                    static_cast<uintptr_t>(value));
            if(!timeValue) return 0;
            if(timeValue->epoch == 0 &&
               !(timeValue->value == 0 && timeValue->timescale == -1 &&
                 timeValue->flags == UINT32_MAX)) {
                memcpy(&argument.value, &timeValue->value, sizeof(uint64_t));
                memcpy(&argument.value2, &timeValue->timescale, sizeof(uint64_t));
            } else {
                argument.value = 0;
                argument.value2 = UINT64_MAX;
                memcpy(completion.argumentPayloads[index].data(),
                       timeValue, sizeof(*timeValue));
                completion.argumentPayloadSizes[index] = sizeof(*timeValue);
            }
        } else if(kind == BlockValueKind::CGAffineTransform) {
            const auto *v = reinterpret_cast<const LC32CGAffineTransform64 *>(
                static_cast<uintptr_t>(value));
            if(!v) return 0;
            const LC32CGAffineTransform32 narrowed = {
                static_cast<float>(v->a), static_cast<float>(v->b),
                static_cast<float>(v->c), static_cast<float>(v->d),
                static_cast<float>(v->tx), static_cast<float>(v->ty),
            };
            argument.value = 0;
            argument.value2 = 1;
            memcpy(completion.argumentPayloads[index].data(),
                   &narrowed, sizeof(narrowed));
            completion.argumentPayloadSizes[index] = sizeof(narrowed);
        } else {
            argument.value = value;
        }
    }

    for(size_t index = 0; index < context.signature.argumentCount; index++) {
        LC32GuestBlockCallbackArgument &argument =
            descriptor.arguments[index];
        if((argument.kind == LC32GuestBlockValueObject ||
            argument.kind == LC32GuestBlockValueObjectPointer) &&
           argument.value) {
            argument.value = reinterpret_cast<uintptr_t>(objc_retain(
                reinterpret_cast<id>(static_cast<uintptr_t>(
                    argument.value))));
        }
    }

    TypedCallbackRegistration registration(completion);
    descriptor.completionToken = registration.Token();
    completion.expected = descriptor;
    const bool invoked =
        Dynarmic_submit_guest_block_callback(&descriptor);
    for(size_t index = 0; index < context.signature.argumentCount; index++) {
        if((descriptor.arguments[index].kind == LC32GuestBlockValueObject ||
            descriptor.arguments[index].kind ==
                LC32GuestBlockValueObjectPointer) &&
           descriptor.arguments[index].value) {
            objc_release(reinterpret_cast<id>(static_cast<uintptr_t>(
                descriptor.arguments[index].value)));
        }
    }
    if(!invoked) {
        fprintf(stderr,
            "LC32: guest block 0x%x rejected on an unregistered "
            "host thread\n", context.block);
        return 0;
    }

    LC32GuestBlockCallbackDescriptor completed = {};
    if(!registration.CopyCompleted(completed)) {
        fprintf(stderr,
            "LC32: guest block 0x%x completed without typed result data\n",
            context.block);
        return 0;
    }

    hostSlot = 0;
    for(size_t index = 0; index < context.signature.argumentCount; index++) {
        const BlockValueKind kind = context.signature.arguments[index];
        if(kind == BlockValueKind::Range) {
            hostSlot += 2;
        } else {
            if(kind == BlockValueKind::CharPointer && hostArguments[hostSlot]) {
                *reinterpret_cast<char *>(static_cast<uintptr_t>(
                    hostArguments[hostSlot])) = static_cast<char>(
                        completed.arguments[index].value);
            } else if(kind == BlockValueKind::ObjectPointer) {
                id retainedValue = registration.TakeObjectArgument(index);
                if(hostArguments[hostSlot]) {
                    const u64 outputValue =
                        reinterpret_cast<uintptr_t>(retainedValue);
                    if(outputValue != initialObjectPointerValues[index]) {
                        *reinterpret_cast<id *>(static_cast<uintptr_t>(
                            hostArguments[hostSlot])) = retainedValue
                            ? objc_autorelease(retainedValue)
                            : nil;
                        retainedValue = nil;
                    }
                }
                if(retainedValue) objc_release(retainedValue);
            }
            hostSlot++;
        }
    }

    if(context.signature.result == BlockValueKind::Object) {
        const u64 result = reinterpret_cast<u64>(objc_autorelease(
            registration.TakeObjectResult()));
        TraceGuestBlockInvocation("return", context, nullptr, result);
        return result;
    }
    if(context.signature.result == BlockValueKind::CMTime) {
        if(structResult) {
            LC32CMTime24 value = {};
            if(registration.CopyResultPayload(&value, sizeof(value))) {
                *structResult = value;
            }
        }
        TraceGuestBlockInvocation("return", context, nullptr, 0);
        return 0;
    }
    const u64 result = NormalizeGuestResult(
        context.signature.result, completed.result);
    TraceGuestBlockInvocation("return", context, nullptr, result);
    return result;
}

static inline u64 PackFloatBits(float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline float UnpackFloatBits(u64 bits) {
    const uint32_t low = static_cast<uint32_t>(bits);
    float value = 0.0f;
    memcpy(&value, &low, sizeof(value));
    return value;
}

static inline u64 PackDoubleBits(double value) {
    u64 bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline double UnpackDoubleBits(u64 bits) {
    double value = 0.0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static inline u64 PackCMTimePointer(const LC32CMTime24 *value) {
    return static_cast<u64>(reinterpret_cast<uintptr_t>(value));
}

static bool SignatureUsesFloatingOrCMTime(const BlockSignature &signature) {
    if(IsFloatingOrCMTimeKind(signature.result)) return true;
    for(size_t index = 0; index < signature.argumentCount; index++) {
        if(IsFloatingOrCMTimeKind(signature.arguments[index])) return true;
    }
    return false;
}

static char SignatureTypeCode(BlockValueKind kind) {
    switch(kind) {
        case BlockValueKind::Float: return 'F';
        case BlockValueKind::Double: return 'D';
        case BlockValueKind::CMTime: return 'T';
        case BlockValueKind::Range: return 'R';
        case BlockValueKind::CGPoint: return 'P';
        case BlockValueKind::CGSize: return 'S';
        case BlockValueKind::CGRect: return 'E';
        case BlockValueKind::CGAffineTransform: return 'A';
        case BlockValueKind::UIEdgeInsets: return 'U';
        default: return 'I';
    }
}

template<typename T>
static inline u64 PackStructPointer(const T *value) {
    return static_cast<u64>(reinterpret_cast<uintptr_t>(value));
}

static id CreateTypedHostBlock(std::shared_ptr<GuestBlockContext> context) {
    // Emit exact ARM64 Objective-C block literals for signatures containing
    // float/double/CMTime so Clang uses the matching s/d/x/x8 registers
    // without touching block invoke pointers (PAC-safe).
    const BlockSignature &sig = context->signature;
    char shape[16] = {};
    size_t pos = 0;
    shape[pos++] = SignatureTypeCode(sig.result);
    shape[pos++] = ':';
    for(size_t index = 0; index < sig.argumentCount; index++) {
        shape[pos++] = SignatureTypeCode(sig.arguments[index]);
    }
    shape[pos] = '\0';

    // Aggregate arguments (CGPoint/CGSize/CGRect/CGAffineTransform/UIEdgeInsets)
    if(!strcmp(shape, "I:P"))
        return [^u64(LC32CGPoint64 a0) { const u64 args[] = {PackStructPointer(&a0)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:S"))
        return [^u64(LC32CGSize64 a0) { const u64 args[] = {PackStructPointer(&a0)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:E"))
        return [^u64(LC32CGRect64 a0) { const u64 args[] = {PackStructPointer(&a0)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:A"))
        return [^u64(LC32CGAffineTransform64 a0) { const u64 args[] = {PackStructPointer(&a0)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:U"))
        return [^u64(LC32UIEdgeInsets64 a0) { const u64 args[] = {PackStructPointer(&a0)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:PI"))
        return [^u64(LC32CGPoint64 a0, u64 a1) { const u64 args[] = {PackStructPointer(&a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IP"))
        return [^u64(u64 a0, LC32CGPoint64 a1) { const u64 args[] = {a0, PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:SI"))
        return [^u64(LC32CGSize64 a0, u64 a1) { const u64 args[] = {PackStructPointer(&a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IS"))
        return [^u64(u64 a0, LC32CGSize64 a1) { const u64 args[] = {a0, PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:EI"))
        return [^u64(LC32CGRect64 a0, u64 a1) { const u64 args[] = {PackStructPointer(&a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IE"))
        return [^u64(u64 a0, LC32CGRect64 a1) { const u64 args[] = {a0, PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:EII"))
        return [^u64(LC32CGRect64 a0, u64 a1, u64 a2) { const u64 args[] = {PackStructPointer(&a0), a1, a2}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIE"))
        return [^u64(u64 a0, u64 a1, LC32CGRect64 a2) { const u64 args[] = {a0, a1, PackStructPointer(&a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIP"))
        return [^u64(u64 a0, u64 a1, LC32CGPoint64 a2) { const u64 args[] = {a0, a1, PackStructPointer(&a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:PE"))
        return [^u64(LC32CGPoint64 a0, LC32CGRect64 a1) { const u64 args[] = {PackStructPointer(&a0), PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:EP"))
        return [^u64(LC32CGRect64 a0, LC32CGPoint64 a1) { const u64 args[] = {PackStructPointer(&a0), PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:PP"))
        return [^u64(LC32CGPoint64 a0, LC32CGPoint64 a1) { const u64 args[] = {PackStructPointer(&a0), PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:EE"))
        return [^u64(LC32CGRect64 a0, LC32CGRect64 a1) { const u64 args[] = {PackStructPointer(&a0), PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:SS"))
        return [^u64(LC32CGSize64 a0, LC32CGSize64 a1) { const u64 args[] = {PackStructPointer(&a0), PackStructPointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:AI"))
        return [^u64(LC32CGAffineTransform64 a0, u64 a1) { const u64 args[] = {PackStructPointer(&a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:UI"))
        return [^u64(LC32UIEdgeInsets64 a0, u64 a1) { const u64 args[] = {PackStructPointer(&a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:EIII"))
        return [^u64(LC32CGRect64 a0, u64 a1, u64 a2, u64 a3) { const u64 args[] = {PackStructPointer(&a0), a1, a2, a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:PIII"))
        return [^u64(LC32CGPoint64 a0, u64 a1, u64 a2, u64 a3) { const u64 args[] = {PackStructPointer(&a0), a1, a2, a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IEII"))
        return [^u64(u64 a0, LC32CGRect64 a1, u64 a2, u64 a3) { const u64 args[] = {a0, PackStructPointer(&a1), a2, a3}; return InvokeGuestBlock(*context, args); } copy];

    // Return void / integer / object / pointer (x0)
    if(!strcmp(shape, "I:F"))
        return [^u64(float a0) { const u64 args[] = {PackFloatBits(a0)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:D"))
        return [^u64(double a0) { const u64 args[] = {PackDoubleBits(a0)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:T"))
        return [^u64(LC32CMTime24 a0) { const u64 args[] = {PackCMTimePointer(&a0)}; return InvokeGuestBlock(*context, args); } copy];

    if(!strcmp(shape, "I:FF"))
        return [^u64(float a0, float a1) { const u64 args[] = {PackFloatBits(a0), PackFloatBits(a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:DD"))
        return [^u64(double a0, double a1) { const u64 args[] = {PackDoubleBits(a0), PackDoubleBits(a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:FD"))
        return [^u64(float a0, double a1) { const u64 args[] = {PackFloatBits(a0), PackDoubleBits(a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:DF"))
        return [^u64(double a0, float a1) { const u64 args[] = {PackDoubleBits(a0), PackFloatBits(a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IF"))
        return [^u64(u64 a0, float a1) { const u64 args[] = {a0, PackFloatBits(a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:ID"))
        return [^u64(u64 a0, double a1) { const u64 args[] = {a0, PackDoubleBits(a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:FI"))
        return [^u64(float a0, u64 a1) { const u64 args[] = {PackFloatBits(a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:DI"))
        return [^u64(double a0, u64 a1) { const u64 args[] = {PackDoubleBits(a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:TI"))
        return [^u64(LC32CMTime24 a0, u64 a1) { const u64 args[] = {PackCMTimePointer(&a0), a1}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IT"))
        return [^u64(u64 a0, LC32CMTime24 a1) { const u64 args[] = {a0, PackCMTimePointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:TT"))
        return [^u64(LC32CMTime24 a0, LC32CMTime24 a1) { const u64 args[] = {PackCMTimePointer(&a0), PackCMTimePointer(&a1)}; return InvokeGuestBlock(*context, args); } copy];

    if(!strcmp(shape, "I:FFF"))
        return [^u64(float a0, float a1, float a2) { const u64 args[] = {PackFloatBits(a0), PackFloatBits(a1), PackFloatBits(a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:DDD"))
        return [^u64(double a0, double a1, double a2) { const u64 args[] = {PackDoubleBits(a0), PackDoubleBits(a1), PackDoubleBits(a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IFF"))
        return [^u64(u64 a0, float a1, float a2) { const u64 args[] = {a0, PackFloatBits(a1), PackFloatBits(a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IDD"))
        return [^u64(u64 a0, double a1, double a2) { const u64 args[] = {a0, PackDoubleBits(a1), PackDoubleBits(a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IFI"))
        return [^u64(u64 a0, float a1, u64 a2) { const u64 args[] = {a0, PackFloatBits(a1), a2}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IDI"))
        return [^u64(u64 a0, double a1, u64 a2) { const u64 args[] = {a0, PackDoubleBits(a1), a2}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIF"))
        return [^u64(u64 a0, u64 a1, float a2) { const u64 args[] = {a0, a1, PackFloatBits(a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IID"))
        return [^u64(u64 a0, u64 a1, double a2) { const u64 args[] = {a0, a1, PackDoubleBits(a2)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:FII"))
        return [^u64(float a0, u64 a1, u64 a2) { const u64 args[] = {PackFloatBits(a0), a1, a2}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:DII"))
        return [^u64(double a0, u64 a1, u64 a2) { const u64 args[] = {PackDoubleBits(a0), a1, a2}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:TII"))
        return [^u64(LC32CMTime24 a0, u64 a1, u64 a2) { const u64 args[] = {PackCMTimePointer(&a0), a1, a2}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:ITI"))
        return [^u64(u64 a0, LC32CMTime24 a1, u64 a2) { const u64 args[] = {a0, PackCMTimePointer(&a1), a2}; return InvokeGuestBlock(*context, args); } copy];

    if(!strcmp(shape, "I:FFFF"))
        return [^u64(float a0, float a1, float a2, float a3) { const u64 args[] = {PackFloatBits(a0), PackFloatBits(a1), PackFloatBits(a2), PackFloatBits(a3)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:DDDD"))
        return [^u64(double a0, double a1, double a2, double a3) { const u64 args[] = {PackDoubleBits(a0), PackDoubleBits(a1), PackDoubleBits(a2), PackDoubleBits(a3)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIFF"))
        return [^u64(u64 a0, u64 a1, float a2, float a3) { const u64 args[] = {a0, a1, PackFloatBits(a2), PackFloatBits(a3)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIDD"))
        return [^u64(u64 a0, u64 a1, double a2, double a3) { const u64 args[] = {a0, a1, PackDoubleBits(a2), PackDoubleBits(a3)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIFI"))
        return [^u64(u64 a0, u64 a1, float a2, u64 a3) { const u64 args[] = {a0, a1, PackFloatBits(a2), a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIDI"))
        return [^u64(u64 a0, u64 a1, double a2, u64 a3) { const u64 args[] = {a0, a1, PackDoubleBits(a2), a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IFII"))
        return [^u64(u64 a0, float a1, u64 a2, u64 a3) { const u64 args[] = {a0, PackFloatBits(a1), a2, a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IDII"))
        return [^u64(u64 a0, double a1, u64 a2, u64 a3) { const u64 args[] = {a0, PackDoubleBits(a1), a2, a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IFFI"))
        return [^u64(u64 a0, float a1, float a2, u64 a3) { const u64 args[] = {a0, PackFloatBits(a1), PackFloatBits(a2), a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IDDI"))
        return [^u64(u64 a0, double a1, double a2, u64 a3) { const u64 args[] = {a0, PackDoubleBits(a1), PackDoubleBits(a2), a3}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIIF"))
        return [^u64(u64 a0, u64 a1, u64 a2, float a3) { const u64 args[] = {a0, a1, a2, PackFloatBits(a3)}; return InvokeGuestBlock(*context, args); } copy];
    if(!strcmp(shape, "I:IIID"))
        return [^u64(u64 a0, u64 a1, u64 a2, double a3) { const u64 args[] = {a0, a1, a2, PackDoubleBits(a3)}; return InvokeGuestBlock(*context, args); } copy];

    // AVAssetImageGenerator -generateCGImagesAsynchronouslyForTimes:completionHandler:
    if(!strcmp(shape, "I:TITII"))
        return [^u64(LC32CMTime24 a0, u64 a1, LC32CMTime24 a2, u64 a3, u64 a4) {
            const u64 args[] = {PackCMTimePointer(&a0), a1, PackCMTimePointer(&a2), a3, a4};
            return InvokeGuestBlock(*context, args);
        } copy];

    // Return float (s0)
    if(!strcmp(shape, "F:"))
        return [^float { return UnpackFloatBits(InvokeGuestBlock(*context, nullptr)); } copy];
    if(!strcmp(shape, "F:F"))
        return [^float(float a0) { const u64 args[] = {PackFloatBits(a0)}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:D"))
        return [^float(double a0) { const u64 args[] = {PackDoubleBits(a0)}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:I"))
        return [^float(u64 a0) { const u64 args[] = {a0}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:FF"))
        return [^float(float a0, float a1) { const u64 args[] = {PackFloatBits(a0), PackFloatBits(a1)}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:IF"))
        return [^float(u64 a0, float a1) { const u64 args[] = {a0, PackFloatBits(a1)}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:FI"))
        return [^float(float a0, u64 a1) { const u64 args[] = {PackFloatBits(a0), a1}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:II"))
        return [^float(u64 a0, u64 a1) { const u64 args[] = {a0, a1}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:FFF"))
        return [^float(float a0, float a1, float a2) { const u64 args[] = {PackFloatBits(a0), PackFloatBits(a1), PackFloatBits(a2)}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:IFF"))
        return [^float(u64 a0, float a1, float a2) { const u64 args[] = {a0, PackFloatBits(a1), PackFloatBits(a2)}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "F:FFFF"))
        return [^float(float a0, float a1, float a2, float a3) { const u64 args[] = {PackFloatBits(a0), PackFloatBits(a1), PackFloatBits(a2), PackFloatBits(a3)}; return UnpackFloatBits(InvokeGuestBlock(*context, args)); } copy];

    // Return double (d0)
    if(!strcmp(shape, "D:"))
        return [^double { return UnpackDoubleBits(InvokeGuestBlock(*context, nullptr)); } copy];
    if(!strcmp(shape, "D:D"))
        return [^double(double a0) { const u64 args[] = {PackDoubleBits(a0)}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:F"))
        return [^double(float a0) { const u64 args[] = {PackFloatBits(a0)}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:I"))
        return [^double(u64 a0) { const u64 args[] = {a0}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:DD"))
        return [^double(double a0, double a1) { const u64 args[] = {PackDoubleBits(a0), PackDoubleBits(a1)}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:ID"))
        return [^double(u64 a0, double a1) { const u64 args[] = {a0, PackDoubleBits(a1)}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:DI"))
        return [^double(double a0, u64 a1) { const u64 args[] = {PackDoubleBits(a0), a1}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:II"))
        return [^double(u64 a0, u64 a1) { const u64 args[] = {a0, a1}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:DDD"))
        return [^double(double a0, double a1, double a2) { const u64 args[] = {PackDoubleBits(a0), PackDoubleBits(a1), PackDoubleBits(a2)}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:IDD"))
        return [^double(u64 a0, double a1, double a2) { const u64 args[] = {a0, PackDoubleBits(a1), PackDoubleBits(a2)}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];
    if(!strcmp(shape, "D:DDDD"))
        return [^double(double a0, double a1, double a2, double a3) { const u64 args[] = {PackDoubleBits(a0), PackDoubleBits(a1), PackDoubleBits(a2), PackDoubleBits(a3)}; return UnpackDoubleBits(InvokeGuestBlock(*context, args)); } copy];

    // Return CMTime (x8 indirect return)
    if(!strcmp(shape, "T:"))
        return [^LC32CMTime24 { LC32CMTime24 ret = {}; (void)InvokeGuestBlock(*context, nullptr, &ret); return ret; } copy];
    if(!strcmp(shape, "T:T"))
        return [^LC32CMTime24(LC32CMTime24 a0) { LC32CMTime24 ret = {}; const u64 args[] = {PackCMTimePointer(&a0)}; (void)InvokeGuestBlock(*context, args, &ret); return ret; } copy];
    if(!strcmp(shape, "T:I"))
        return [^LC32CMTime24(u64 a0) { LC32CMTime24 ret = {}; const u64 args[] = {a0}; (void)InvokeGuestBlock(*context, args, &ret); return ret; } copy];
    if(!strcmp(shape, "T:D"))
        return [^LC32CMTime24(double a0) { LC32CMTime24 ret = {}; const u64 args[] = {PackDoubleBits(a0)}; (void)InvokeGuestBlock(*context, args, &ret); return ret; } copy];
    if(!strcmp(shape, "T:TI"))
        return [^LC32CMTime24(LC32CMTime24 a0, u64 a1) { LC32CMTime24 ret = {}; const u64 args[] = {PackCMTimePointer(&a0), a1}; (void)InvokeGuestBlock(*context, args, &ret); return ret; } copy];
    if(!strcmp(shape, "T:IT"))
        return [^LC32CMTime24(u64 a0, LC32CMTime24 a1) { LC32CMTime24 ret = {}; const u64 args[] = {a0, PackCMTimePointer(&a1)}; (void)InvokeGuestBlock(*context, args, &ret); return ret; } copy];
    if(!strcmp(shape, "T:TT"))
        return [^LC32CMTime24(LC32CMTime24 a0, LC32CMTime24 a1) { LC32CMTime24 ret = {}; const u64 args[] = {PackCMTimePointer(&a0), PackCMTimePointer(&a1)}; (void)InvokeGuestBlock(*context, args, &ret); return ret; } copy];

    fprintf(stderr,
        "LC32: unsupported guest block float/double/CMTime shape %s (%s) "
        "at 0x%x\n",
        shape, context->encoding, context->block);
    return nil;
}

static id CreateRawHostBlock(
        std::shared_ptr<GuestBlockContext> context) {
    if(SignatureUsesFloatingOrCMTime(context->signature)) {
        return CreateTypedHostBlock(context);
    }
    id nativeBlock = nil;
    switch(context->signature.hostArgumentSlots) {
        case 0: {
            nativeBlock = [^u64 {
                return InvokeGuestBlock(*context, nullptr);
            } copy];
            break;
        }
        case 1: {
            nativeBlock = [^u64(u64 argument0) {
                const u64 arguments[] = {argument0};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
        case 2: {
            nativeBlock = [^u64(u64 argument0, u64 argument1) {
                const u64 arguments[] = {argument0, argument1};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
        case 3: {
            nativeBlock = [^u64(u64 argument0, u64 argument1,
                                u64 argument2) {
                const u64 arguments[] = {
                    argument0, argument1, argument2};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
        case 4: {
            nativeBlock = [^u64(u64 argument0, u64 argument1,
                                u64 argument2, u64 argument3) {
                const u64 arguments[] = {
                    argument0, argument1, argument2, argument3};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
        case 5: {
            nativeBlock = [^u64(u64 argument0, u64 argument1,
                                u64 argument2, u64 argument3,
                                u64 argument4) {
                const u64 arguments[] = {argument0, argument1, argument2,
                    argument3, argument4};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
        case 6: {
            nativeBlock = [^u64(u64 argument0, u64 argument1,
                                u64 argument2, u64 argument3,
                                u64 argument4, u64 argument5) {
                const u64 arguments[] = {argument0, argument1, argument2,
                    argument3, argument4, argument5};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
        case 7: {
            nativeBlock = [^u64(u64 argument0, u64 argument1,
                                u64 argument2, u64 argument3,
                                u64 argument4, u64 argument5,
                                u64 argument6) {
                const u64 arguments[] = {argument0, argument1, argument2,
                    argument3, argument4, argument5, argument6};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
        case 8: {
            nativeBlock = [^u64(u64 argument0, u64 argument1,
                                u64 argument2, u64 argument3,
                                u64 argument4, u64 argument5,
                                u64 argument6, u64 argument7) {
                const u64 arguments[] = {argument0, argument1, argument2,
                    argument3, argument4, argument5, argument6, argument7};
                return InvokeGuestBlock(*context, arguments);
            } copy];
            break;
        }
    }
    return nativeBlock;
}

} // namespace

extern "C" u32 LC32CompleteTypedGuestBlock(
        u32 guestDescriptor, u32, u32) {
    return CompleteTypedGuestBlock(guestDescriptor);
}

extern "C" u32 LC32ReadGuestBlockCallbackPayload(
        u32 guestRequest, u32, u32) {
    LC32GuestBlockPayloadRequest req = {};
    if(!guestRequest ||
       Dynarmic_mem_1read(guestRequest, sizeof(req),
           reinterpret_cast<char *>(&req)) != 0 ||
       !req.completionToken || !req.guestAddress || !req.byteSize ||
       req.byteSize > 24 ||
       req.argumentIndex >= LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS) {
        return 0;
    }
    std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
    auto iterator = TypedCallbackCompletions.find(req.completionToken);
    if(iterator == TypedCallbackCompletions.end()) return 0;
    const TypedCallbackCompletion &completion = *iterator->second;
    if(completion.argumentPayloadSizes[req.argumentIndex] != req.byteSize) {
        return 0;
    }
    return Dynarmic_mem_1write(req.guestAddress, req.byteSize,
        const_cast<char *>(reinterpret_cast<const char *>(
            completion.argumentPayloads[req.argumentIndex].data()))) == 0;
}

extern "C" u32 LC32WriteGuestBlockCallbackResultPayload(
        u32 guestRequest, u32, u32) {
    LC32GuestBlockPayloadRequest req = {};
    if(!guestRequest ||
       Dynarmic_mem_1read(guestRequest, sizeof(req),
           reinterpret_cast<char *>(&req)) != 0 ||
       !req.completionToken || !req.guestAddress || !req.byteSize ||
       req.byteSize > 24 || req.argumentIndex != UINT32_MAX) {
        return 0;
    }
    std::array<u8, 24> data = {};
    if(Dynarmic_mem_1read(req.guestAddress, req.byteSize,
           reinterpret_cast<char *>(data.data())) != 0) {
        return 0;
    }
    std::lock_guard<std::mutex> lock(TypedCallbackCompletionMutex);
    auto iterator = TypedCallbackCompletions.find(req.completionToken);
    if(iterator == TypedCallbackCompletions.end()) return 0;
    TypedCallbackCompletion &completion = *iterator->second;
    completion.resultPayload = data;
    completion.resultPayloadSize = req.byteSize;
    return 1;
}

// Relay a non-void guest selector callback through the existing typed-block
// completion protocol (LC32GuestBlockCallbackKindInvoke + objc_msgSend) so
// guest-to-host object conversion and retention happen on the executor thread
// without changing the fixed 160-byte LC32GuestBlockCallbackDescriptor ABI.
extern "C" bool LC32SubmitTypedGuestSelectorCallback(
        uint32_t guestSelf,
        uint32_t guestSelector,
        uint32_t guestObjCMsgSend,
        uint32_t resultKind,
        const struct LC32GuestBlockCallbackArgument *arguments,
        uint32_t argumentCount,
        uint64_t *resultOut) {
    if(!guestSelf || !guestSelector || !guestObjCMsgSend ||
       argumentCount > LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS - 1 ||
       (argumentCount > 0 && !arguments)) {
        return false;
    }

    switch(static_cast<LC32GuestBlockValueKind>(resultKind)) {
        case LC32GuestBlockValueVoid:
        case LC32GuestBlockValueObject:
        case LC32GuestBlockValueSignedChar:
        case LC32GuestBlockValueSigned32:
        case LC32GuestBlockValueUnsigned32:
        case LC32GuestBlockValueSigned64:
        case LC32GuestBlockValueUnsigned64:
            break;
        default:
            return false;
    }

    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindInvoke;
    descriptor.guestBlock = guestSelf;
    descriptor.guestInvoke = guestObjCMsgSend;
    descriptor.resultKind = resultKind;
    descriptor.argumentCount = 1 + argumentCount;
    descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[0].value = guestSelector;
    for(uint32_t index = 0; index < argumentCount; index++) {
        const LC32GuestBlockCallbackArgument &argument = arguments[index];
        if(argument.reserved != 0) return false;
        switch(static_cast<LC32GuestBlockValueKind>(argument.kind)) {
            case LC32GuestBlockValueObject:
            case LC32GuestBlockValueSignedChar:
            case LC32GuestBlockValueSigned32:
            case LC32GuestBlockValueUnsigned32:
            case LC32GuestBlockValueSigned64:
            case LC32GuestBlockValueUnsigned64:
            case LC32GuestBlockValueRange:
                break;
            default:
                return false;
        }
        descriptor.arguments[1 + index] = argument;
    }

    TypedCallbackCompletion completion;
    TypedCallbackRegistration registration(completion);
    descriptor.completionToken = registration.Token();
    completion.expected = descriptor;
    if(!Dynarmic_submit_guest_block_callback(&descriptor)) {
        return false;
    }

    LC32GuestBlockCallbackDescriptor completed = {};
    if(!registration.CopyCompleted(completed)) {
        return false;
    }
    if(resultOut) {
        if(resultKind == LC32GuestBlockValueObject) {
            *resultOut = reinterpret_cast<u64>(objc_autorelease(
                registration.TakeObjectResult()));
        } else {
            *resultOut = NormalizeGuestResult(
                static_cast<BlockValueKind>(resultKind), completed.result);
        }
    }
    return true;
}

extern "C" u64 LC32CreateHostBlockWithSignatureHint(
        u32 guestBlock, const char *signatureHint) {
    const u32 copiedGuestBlock = LC32CopyGuestBlock(guestBlock);
    if(!copiedGuestBlock) return 0;

    GuestBlockLiteral32 literal = {};
    if(Dynarmic_mem_1read(copiedGuestBlock, sizeof(literal),
            reinterpret_cast<char *>(&literal)) != 0 ||
       !literal.invoke) {
        fprintf(stderr,
            "LC32: cannot bridge guest block 0x%x without a readable "
            "invoke pointer\n", copiedGuestBlock);
        LC32ReleaseGuestBlock(copiedGuestBlock);
        return 0;
    }

    char encoding[128] = {};
    if(literal.flags & BlockHasSignature) {
        u32 signatureAddress = 0;
        const u32 signatureOffset = 8 +
            ((literal.flags & BlockHasCopyDispose) ? 8 : 0);
        if(!literal.descriptor ||
           Dynarmic_mem_1read(literal.descriptor + signatureOffset,
                sizeof(signatureAddress),
                reinterpret_cast<char *>(&signatureAddress)) != 0 ||
           !ReadCString(signatureAddress, encoding, sizeof(encoding))) {
            fprintf(stderr,
                "LC32: cannot read signature for guest block 0x%x\n",
                copiedGuestBlock);
            LC32ReleaseGuestBlock(copiedGuestBlock);
            return 0;
        }
    } else {
        const char *fallback =
            (signatureHint && signatureHint[0] != '\0')
                ? signatureHint
                : "v4@?0";
        if(strlcpy(encoding, fallback, sizeof(encoding)) >=
           sizeof(encoding)) {
            fprintf(stderr,
                "LC32: fallback signature too long for guest block 0x%x\n",
                copiedGuestBlock);
            LC32ReleaseGuestBlock(copiedGuestBlock);
            return 0;
        }
        static std::atomic<bool> warnedMissingSignature{false};
        if(!warnedMissingSignature.exchange(
                true, std::memory_order_relaxed)) {
            fprintf(stderr,
                "LC32: guest block 0x%x lacks BLOCK_HAS_SIGNATURE; "
                "using fallback signature %s\n",
                copiedGuestBlock, encoding);
        }
    }

    BlockSignature signature;
    if(!ParseBlockSignature(encoding, signature)) {
        fprintf(stderr,
            "LC32: unsupported guest block signature %s at 0x%x\n",
            encoding, copiedGuestBlock);
        LC32ReleaseGuestBlock(copiedGuestBlock);
        return 0;
    }

    TraceGuestBlockCreation(
        guestBlock, copiedGuestBlock, literal, encoding);

    std::shared_ptr<GuestBlockContext> context =
        std::make_shared<GuestBlockContext>(
            copiedGuestBlock, literal, signature, encoding);
    id nativeBlock = CreateRawHostBlock(context);
    if(!nativeBlock) return 0;

    [nativeBlock setGuest_self:copiedGuestBlock];
#if __has_feature(objc_arc)
    void *retainedBlock = (__bridge_retained void *)nativeBlock;
    return (u64)objc_autorelease((__bridge id)retainedBlock);
#else
    return (u64)[nativeBlock autorelease];
#endif
}

extern "C" u64 LC32CreateHostBlock(u32 guestBlock) {
    return LC32CreateHostBlockWithSignatureHint(guestBlock, nullptr);
}

/* Focused integration hook used by test/block_bridge.m. The guest supplies a
 * real ARM32 block; invoking its native wrapper on a global queue exercises
 * the same unregistered-host-thread path used by Foundation completion APIs. */
extern "C" u32 LC32TestInvokeTypedGuestBlockOnWorker(
        u32 guestBlock, u32 testKind, u32) {
    id nativeBlock = reinterpret_cast<id>(static_cast<uintptr_t>(
        LC32CreateHostBlock(guestBlock)));
    if(!nativeBlock) return 0;
    objc_retain(nativeBlock);

    __block bool passed = false;
    dispatch_sync(dispatch_get_global_queue(
            DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            switch(testKind) {
                case 1: {
                    using Callback = int32_t (^)(id, uint64_t, BOOL *);
                    BOOL stop = NO;
                    const int32_t result = ((Callback)nativeBlock)(
                        @"worker", UINT64_C(0x1122334455667788), &stop);
                    passed = result == -37 && stop;
                    break;
                }
                case 2: {
                    using Callback = id (^)(id, id, id, id, int64_t);
                    id first = @"first";
                    id result = ((Callback)nativeBlock)(first, @"second",
                        @"third", @"fourth",
                        -INT64_C(0x102030405060708));
                    passed = result == first;
                    if(!passed) {
                        fprintf(stderr,
                            "LC32 block test: five-argument result=%p "
                            "expected=%p\n", result, first);
                    }
                    break;
                }
                case 3: {
                    using Callback = uint64_t (^)(int64_t, uint64_t);
                    const uint64_t result = ((Callback)nativeBlock)(
                        -INT64_C(0x102030405060708),
                        UINT64_C(0xfedcba9876543210));
                    passed = result == UINT64_C(0x8877665544332211);
                    if(!passed) {
                        fprintf(stderr,
                            "LC32 block test: unsigned-64 result=0x%llx\n",
                            result);
                    }
                    break;
                }
                case 4: {
                    using Callback = int64_t (^)(int32_t);
                    const int64_t result = ((Callback)nativeBlock)(-19);
                    passed = result == -INT64_C(0x11223344556677);
                    break;
                }
            }
        }
    });
    objc_release(nativeBlock);
    return passed;
}

/* Selector-based NSNotificationCenter observers are represented by native
 * mirror objects.  Post from an ordinary host worker so the integration test
 * also covers delivery when that worker has no guest JIT in TLS. */
extern "C" u32 LC32TestPostNotificationOnWorker(u32, u32, u32) {
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(
            DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            [[NSNotificationCenter defaultCenter]
                postNotificationName:
                    @"LC32GuestSelectorWorkerNotification"
                              object:nil];
        }
        dispatch_semaphore_signal(finished);
    });
    const long result = dispatch_semaphore_wait(finished,
        dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
#if !OS_OBJECT_USE_OBJC
    dispatch_release(finished);
#endif
    return result == 0;
}
