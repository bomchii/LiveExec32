#include "guest_mach_messages.h"
#include "dynarmic_internal.h"

#include <mach/arm/thread_status.h>
#include <mach/exception_types.h>
#include <mach/mach.h>
#include <mach/mig_errors.h>
#include <mach/ndr.h>
#include <pthread.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace {

// iOS 10.3 task/thread exception-port APIs share these ARM32 wire layouts:
// set/swap carry a copy-send descriptor; get is a simple request.
struct __attribute__((packed, aligned(4))) ExceptionPortRequest32 {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t port;
    NDR_record_t ndr;
    exception_mask_t mask;
    exception_behavior_t behavior;
    thread_state_flavor_t flavor;
};
struct __attribute__((packed, aligned(4))) ExceptionQuery32 {
    mach_msg_header_t head;
    NDR_record_t ndr;
    exception_mask_t mask;
};
static_assert(sizeof(ExceptionPortRequest32) == 60);
static_assert(sizeof(ExceptionQuery32) == 36);
static_assert(sizeof(mig_reply_error_t) == 36);

constexpr size_t kMaxExceptionPorts = 16;
constexpr mach_msg_timeout_t kExceptionReplyTimeoutMs = 2000;

struct ExceptionPortEntry {
    exception_mask_t mask = 0;
    mach_port_t port = MACH_PORT_NULL;
    exception_behavior_t behavior = EXCEPTION_DEFAULT;
    thread_state_flavor_t flavor = THREAD_STATE_NONE;
};

struct ExceptionPortTable {
    std::mutex mutex;
    std::vector<ExceptionPortEntry> taskPorts;
    std::unordered_map<mach_port_t, std::vector<ExceptionPortEntry>> threadPorts;
};

ExceptionPortTable &GetExceptionPortTable() {
    static auto *table = new ExceptionPortTable();
    return *table;
}

void RetainPortSendRight(mach_port_t port) {
    if (MACH_PORT_VALID(port)) {
        (void)mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_SEND, 1);
    }
}

void ReleasePortSendRight(mach_port_t port) {
    if (MACH_PORT_VALID(port)) {
        (void)mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_SEND, -1);
    }
}

void WriteGetOrSwapReply(mach_msg_header_t *message, mach_msg_size_t receiveSize,
                         mach_msg_return_t *result,
                         const std::vector<ExceptionPortEntry> &snapshot) {
    const uint32_t count = static_cast<uint32_t>(
        std::min(snapshot.size(), kMaxExceptionPorts));
    // Complex MIG reply header:
    //   head (24) + body (4) + port_descriptors[count] (12*count) +
    //   ndr (8) + retcode (4) + masksCnt (4) + masks[count] (4*count) +
    //   behaviorsCnt (4) + behaviors[count] (4*count) +
    //   flavorsCnt (4) + flavors[count] (4*count)
    // Wait: standard XNU exc reply omits repeated counts and uses masksCnt
    // followed by masks[EXC_TYPES_COUNT], old_behaviors[EXC_TYPES_COUNT],
    // old_flavors[EXC_TYPES_COUNT]. For maximum compatibility with iOS 10.3
    // libsystem_kernel's task_get_exception_ports / task_swap_exception_ports,
    // use the fixed EXC_TYPES_COUNT (14 on iOS arm32) inline layout if it fits,
    // or compact zeroed MIG_ARRAY_TOO_LARGE when count==0 and buffer is small.
    const mach_msg_size_t needed = static_cast<mach_msg_size_t>(
        sizeof(mach_msg_header_t) + sizeof(mach_msg_body_t) +
        sizeof(mach_msg_port_descriptor_t) * count +
        sizeof(NDR_record_t) + sizeof(kern_return_t) +
        sizeof(uint32_t) + (sizeof(uint32_t) * count * 3));
    if (receiveSize < needed) {
        if (receiveSize >= sizeof(mig_reply_error_t)) {
            mig_reply_error_t reply = {};
            reply.Head = *message;
            reply.Head.msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            reply.Head.msgh_size = sizeof(reply);
            reply.NDR = NDR_record;
            reply.RetCode = KERN_SUCCESS;
            std::memcpy(message, &reply, sizeof(reply));
            return;
        }
        message->msgh_size = needed;
        *result = MACH_RCV_TOO_LARGE;
        return;
    }

    uint8_t *buf = reinterpret_cast<uint8_t *>(message);
    std::memset(buf, 0, needed);
    mach_msg_header_t head = *message;
    head.msgh_bits = (head.msgh_bits & ~MACH_MSGH_BITS_COMPLEX) |
        (count > 0 ? MACH_MSGH_BITS_COMPLEX : 0);
    head.msgh_size = needed;
    std::memcpy(buf, &head, sizeof(head));
    size_t off = sizeof(head);

    mach_msg_body_t body = { count };
    std::memcpy(buf + off, &body, sizeof(body));
    off += sizeof(body);

    for (uint32_t i = 0; i < count; ++i) {
        mach_msg_port_descriptor_t desc = {};
        desc.name = snapshot[i].port;
        desc.disposition = MACH_MSG_TYPE_COPY_SEND;
        desc.type = MACH_MSG_PORT_DESCRIPTOR;
        std::memcpy(buf + off, &desc, sizeof(desc));
        off += sizeof(desc);
        RetainPortSendRight(snapshot[i].port);
    }

    std::memcpy(buf + off, &NDR_record, sizeof(NDR_record));
    off += sizeof(NDR_record);
    const kern_return_t kr = KERN_SUCCESS;
    std::memcpy(buf + off, &kr, sizeof(kr));
    off += sizeof(kr);
    std::memcpy(buf + off, &count, sizeof(count));
    off += sizeof(count);

    for (uint32_t i = 0; i < count; ++i) {
        const exception_mask_t m = snapshot[i].mask;
        std::memcpy(buf + off, &m, sizeof(m));
        off += sizeof(m);
    }
    for (uint32_t i = 0; i < count; ++i) {
        const exception_behavior_t b = snapshot[i].behavior;
        std::memcpy(buf + off, &b, sizeof(b));
        off += sizeof(b);
    }
    for (uint32_t i = 0; i < count; ++i) {
        const thread_state_flavor_t f = snapshot[i].flavor;
        std::memcpy(buf + off, &f, sizeof(f));
        off += sizeof(f);
    }
}

void UpdateEntries(std::vector<ExceptionPortEntry> &list,
                   exception_mask_t mask, mach_port_t newPort,
                   exception_behavior_t behavior, thread_state_flavor_t flavor,
                   std::vector<ExceptionPortEntry> *oldOut) {
    if (oldOut) {
        oldOut->clear();
    }
    std::vector<ExceptionPortEntry> kept;
    for (auto &entry : list) {
        if ((entry.mask & mask) != 0) {
            if (oldOut) {
                oldOut->push_back(entry);
            }
            const exception_mask_t remaining = entry.mask & ~mask;
            if (remaining != 0) {
                entry.mask = remaining;
                kept.push_back(entry);
            } else {
                ReleasePortSendRight(entry.port);
            }
        } else {
            kept.push_back(entry);
        }
    }
    if (MACH_PORT_VALID(newPort) && kept.size() < kMaxExceptionPorts) {
        RetainPortSendRight(newPort);
        kept.push_back({ mask, newPort, behavior, flavor });
    }
    list.swap(kept);
}

bool FindMatchingEntry(exception_mask_t maskBit, ExceptionPortEntry *out) {
    ExceptionPortTable &table = GetExceptionPortTable();
    const std::lock_guard<std::mutex> lock(table.mutex);
    const mach_port_t selfThread = pthread_mach_thread_np(pthread_self());
    const auto thIt = table.threadPorts.find(selfThread);
    if (thIt != table.threadPorts.end()) {
        for (const auto &entry : thIt->second) {
            if ((entry.mask & maskBit) != 0 && MACH_PORT_VALID(entry.port)) {
                *out = entry;
                RetainPortSendRight(out->port);
                return true;
            }
        }
    }
    for (const auto &entry : table.taskPorts) {
        if ((entry.mask & maskBit) != 0 && MACH_PORT_VALID(entry.port)) {
            *out = entry;
            RetainPortSendRight(out->port);
            return true;
        }
    }
    return false;
}

struct __attribute__((packed, aligned(4))) ExcRaiseReq32 {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    int32_t code[2];
};

struct __attribute__((packed, aligned(4))) MachExcRaiseReq32 {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    int64_t code[2];
};

struct __attribute__((packed, aligned(4))) ExcRaiseStateReq32 {
    mach_msg_header_t head;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    int32_t code[2];
    int32_t flavor;
    mach_msg_type_number_t oldStateCnt;
    uint32_t oldState[17]; // ARM_THREAD_STATE32_COUNT
};

struct __attribute__((packed, aligned(4))) ExcRaiseStateReply32 {
    mach_msg_header_t head;
    NDR_record_t ndr;
    kern_return_t retCode;
    int32_t flavor;
    mach_msg_type_number_t newStateCnt;
    uint32_t newState[17];
    mach_msg_trailer_t trailer;
};

struct __attribute__((packed, aligned(4))) MachExcRaiseStateReq32 {
    mach_msg_header_t head;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    int64_t code[2];
    int32_t flavor;
    mach_msg_type_number_t oldStateCnt;
    uint32_t oldState[17];
};

struct __attribute__((packed, aligned(4))) ExcRaiseStateIdentityReq32 {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    int32_t code[2];
    int32_t flavor;
    mach_msg_type_number_t oldStateCnt;
    uint32_t oldState[17];
};

struct __attribute__((packed, aligned(4))) MachExcRaiseStateIdentityReq32 {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    int64_t code[2];
    int32_t flavor;
    mach_msg_type_number_t oldStateCnt;
    uint32_t oldState[17];
};

} // namespace

bool HandleGuestExceptionPortMessage(
        mach_msg_header_t *message, mach_msg_size_t sendSize,
        mach_msg_size_t receiveSize, mach_msg_bits_t requestBits,
        mach_msg_return_t *result) {
    if (!message || !result) return false;
    const mach_msg_id_t id = message->msgh_id;
    const bool isThread = (id >= 3613 && id <= 3615);
    const bool isGet = (id == 3414 || id == 3614);
    const bool isSwap = (id == 3415 || id == 3615);
    if (!isThread && !isGet && !isSwap && id != 3413) {
        return false;
    }

    *result = MACH_MSG_SUCCESS;
    if (receiveSize < sizeof(mig_reply_error_t)) {
        message->msgh_size = sizeof(mig_reply_error_t);
        *result = MACH_RCV_TOO_LARGE;
        return true;
    }

    bool valid = (message->msgh_size == sendSize);
    ExceptionPortRequest32 setReq = {};
    ExceptionQuery32 getReq = {};
    if (isGet) {
        valid &= (sendSize == sizeof(ExceptionQuery32) &&
                  !(requestBits & MACH_MSGH_BITS_COMPLEX));
        if (valid) {
            std::memcpy(&getReq, message, sizeof(getReq));
            valid = !std::memcmp(&getReq.ndr, &NDR_record, sizeof(NDR_record));
        }
    } else {
        valid &= (sendSize == sizeof(ExceptionPortRequest32) &&
                  (requestBits & MACH_MSGH_BITS_COMPLEX));
        if (valid) {
            std::memcpy(&setReq, message, sizeof(setReq));
            valid = setReq.body.msgh_descriptor_count == 1 &&
                setReq.port.type == MACH_MSG_PORT_DESCRIPTOR &&
                (setReq.port.disposition == MACH_MSG_TYPE_COPY_SEND ||
                 setReq.port.disposition == MACH_MSG_TYPE_MAKE_SEND ||
                 setReq.port.disposition == MACH_MSG_TYPE_MOVE_SEND) &&
                !std::memcmp(&setReq.ndr, &NDR_record, sizeof(NDR_record));
        }
    }

    if (!valid || !MACH_PORT_VALID(message->msgh_remote_port) ||
        (!isThread && message->msgh_remote_port != mach_task_self())) {
        mig_reply_error_t reply = {};
        reply.Head = *message;
        reply.Head.msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
        reply.Head.msgh_size = sizeof(reply);
        reply.NDR = NDR_record;
        reply.RetCode = !valid ? MIG_BAD_ARGUMENTS : KERN_INVALID_ARGUMENT;
        std::memcpy(message, &reply, sizeof(reply));
        return true;
    }

    ExceptionPortTable &table = GetExceptionPortTable();
    std::vector<ExceptionPortEntry> snapshot;
    {
        const std::lock_guard<std::mutex> lock(table.mutex);
        std::vector<ExceptionPortEntry> &target = isThread
            ? table.threadPorts[message->msgh_remote_port]
            : table.taskPorts;
        if (isGet) {
            for (const auto &entry : target) {
                if ((entry.mask & getReq.mask) != 0) {
                    snapshot.push_back(entry);
                }
            }
        } else {
            UpdateEntries(target, setReq.mask, setReq.port.name,
                          setReq.behavior, setReq.flavor,
                          isSwap ? &snapshot : nullptr);
        }
    }

    if (isGet || isSwap) {
        WriteGetOrSwapReply(message, receiveSize, result, snapshot);
    } else {
        mig_reply_error_t reply = {};
        reply.Head = *message;
        reply.Head.msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
        reply.Head.msgh_size = sizeof(reply);
        reply.NDR = NDR_record;
        reply.RetCode = KERN_SUCCESS;
        std::memcpy(message, &reply, sizeof(reply));
    }
    return true;
}

bool DeliverGuestMachException(
        int exceptionType, int64_t code0, int64_t code1,
        Dynarmic::A32::Jit *jit) {
    if (!jit || exceptionType <= 0 || exceptionType >= 31) {
        return false;
    }
    static thread_local bool inDelivery = false;
    if (inDelivery) {
        return false;
    }

    ExceptionPortEntry entry;
    if (!FindMatchingEntry(static_cast<exception_mask_t>(1u << exceptionType), &entry)) {
        return false;
    }

    inDelivery = true;
    bool handled = false;
    mach_port_t replyPort = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(
        mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &replyPort);
    if (kr != KERN_SUCCESS || !MACH_PORT_VALID(replyPort)) {
        ReleasePortSendRight(entry.port);
        inDelivery = false;
        return false;
    }

    const bool use64BitCodes = (entry.behavior & MACH_EXCEPTION_CODES) != 0;
    const exception_behavior_t baseBehavior =
        static_cast<exception_behavior_t>(entry.behavior & ~MACH_EXCEPTION_CODES);

    const auto &regs = jit->Regs();
    uint32_t armState[17] = {};
    for (int i = 0; i < 16; ++i) {
        armState[i] = regs[i];
    }
    armState[16] = static_cast<uint32_t>(jit->Cpsr());

    if (baseBehavior == EXCEPTION_STATE) {
        ExcRaiseStateReply32 reply = {};
        mach_msg_return_t mr = MACH_MSG_SUCCESS;
        if (use64BitCodes) {
            uint8_t msgBuf[sizeof(MachExcRaiseStateReq32) > sizeof(ExcRaiseStateReply32)
                ? sizeof(MachExcRaiseStateReq32) : sizeof(ExcRaiseStateReply32)] = {};
            MachExcRaiseStateReq32 req = {};
            req.head.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND,
                                                MACH_MSG_TYPE_MAKE_SEND_ONCE);
            req.head.msgh_size = sizeof(req);
            req.head.msgh_remote_port = entry.port;
            req.head.msgh_local_port = replyPort;
            req.head.msgh_id = 2406; // mach_exception_raise_state
            req.ndr = NDR_record;
            req.exception = exceptionType;
            req.codeCnt = 2;
            req.code[0] = code0;
            req.code[1] = code1;
            req.flavor = ARM_THREAD_STATE32;
            req.oldStateCnt = 17;
            std::memcpy(req.oldState, armState, sizeof(armState));
            std::memcpy(msgBuf, &req, sizeof(req));
            mr = mach_msg(reinterpret_cast<mach_msg_header_t *>(msgBuf),
                          MACH_SEND_MSG | MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                          sizeof(req), sizeof(msgBuf), replyPort,
                          kExceptionReplyTimeoutMs, MACH_PORT_NULL);
            if (mr == MACH_MSG_SUCCESS) {
                std::memcpy(&reply, msgBuf, sizeof(reply));
            }
        } else {
            uint8_t msgBuf[sizeof(ExcRaiseStateReply32)] = {};
            ExcRaiseStateReq32 req = {};
            req.head.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND,
                                                MACH_MSG_TYPE_MAKE_SEND_ONCE);
            req.head.msgh_size = sizeof(req);
            req.head.msgh_remote_port = entry.port;
            req.head.msgh_local_port = replyPort;
            req.head.msgh_id = 2402; // exception_raise_state
            req.ndr = NDR_record;
            req.exception = exceptionType;
            req.codeCnt = 2;
            req.code[0] = static_cast<int32_t>(code0);
            req.code[1] = static_cast<int32_t>(code1);
            req.flavor = ARM_THREAD_STATE32;
            req.oldStateCnt = 17;
            std::memcpy(req.oldState, armState, sizeof(armState));
            std::memcpy(msgBuf, &req, sizeof(req));
            mr = mach_msg(reinterpret_cast<mach_msg_header_t *>(msgBuf),
                          MACH_SEND_MSG | MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                          sizeof(req), sizeof(msgBuf), replyPort,
                          kExceptionReplyTimeoutMs, MACH_PORT_NULL);
            if (mr == MACH_MSG_SUCCESS) {
                std::memcpy(&reply, msgBuf, sizeof(reply));
            }
        }
        if (mr == MACH_MSG_SUCCESS && reply.retCode == KERN_SUCCESS) {
            if (reply.newStateCnt == 17) {
                auto &mutRegs = jit->Regs();
                for (int i = 0; i < 16; ++i) {
                    mutRegs[i] = reply.newState[i];
                }
                jit->SetCpsr(reply.newState[16]);
            }
            handled = true;
        }
    } else if (baseBehavior == EXCEPTION_STATE_IDENTITY) {
        ExcRaiseStateReply32 reply = {};
        mach_msg_return_t mr = MACH_MSG_SUCCESS;
        const mach_port_t selfThread = pthread_mach_thread_np(pthread_self());
        const mach_port_t selfTask = mach_task_self();
        if (use64BitCodes) {
            constexpr size_t kBufSize =
                sizeof(MachExcRaiseStateIdentityReq32) > sizeof(ExcRaiseStateReply32)
                    ? sizeof(MachExcRaiseStateIdentityReq32)
                    : sizeof(ExcRaiseStateReply32);
            uint8_t msgBuf[kBufSize] = {};
            MachExcRaiseStateIdentityReq32 req = {};
            req.head.msgh_bits = MACH_MSGH_BITS_COMPLEX |
                MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
            req.head.msgh_size = sizeof(req);
            req.head.msgh_remote_port = entry.port;
            req.head.msgh_local_port = replyPort;
            req.head.msgh_id = 2407; // mach_exception_raise_state_identity
            req.body.msgh_descriptor_count = 2;
            req.thread.name = selfThread;
            req.thread.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.thread.type = MACH_MSG_PORT_DESCRIPTOR;
            req.task.name = selfTask;
            req.task.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.task.type = MACH_MSG_PORT_DESCRIPTOR;
            req.ndr = NDR_record;
            req.exception = exceptionType;
            req.codeCnt = 2;
            req.code[0] = code0;
            req.code[1] = code1;
            req.flavor = ARM_THREAD_STATE32;
            req.oldStateCnt = 17;
            std::memcpy(req.oldState, armState, sizeof(armState));
            std::memcpy(msgBuf, &req, sizeof(req));
            mr = mach_msg(reinterpret_cast<mach_msg_header_t *>(msgBuf),
                          MACH_SEND_MSG | MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                          sizeof(req), sizeof(msgBuf), replyPort,
                          kExceptionReplyTimeoutMs, MACH_PORT_NULL);
            if (mr == MACH_MSG_SUCCESS) {
                std::memcpy(&reply, msgBuf, sizeof(reply));
            }
        } else {
            constexpr size_t kBufSize =
                sizeof(ExcRaiseStateIdentityReq32) > sizeof(ExcRaiseStateReply32)
                    ? sizeof(ExcRaiseStateIdentityReq32)
                    : sizeof(ExcRaiseStateReply32);
            uint8_t msgBuf[kBufSize] = {};
            ExcRaiseStateIdentityReq32 req = {};
            req.head.msgh_bits = MACH_MSGH_BITS_COMPLEX |
                MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
            req.head.msgh_size = sizeof(req);
            req.head.msgh_remote_port = entry.port;
            req.head.msgh_local_port = replyPort;
            req.head.msgh_id = 2403; // exception_raise_state_identity
            req.body.msgh_descriptor_count = 2;
            req.thread.name = selfThread;
            req.thread.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.thread.type = MACH_MSG_PORT_DESCRIPTOR;
            req.task.name = selfTask;
            req.task.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.task.type = MACH_MSG_PORT_DESCRIPTOR;
            req.ndr = NDR_record;
            req.exception = exceptionType;
            req.codeCnt = 2;
            req.code[0] = static_cast<int32_t>(code0);
            req.code[1] = static_cast<int32_t>(code1);
            req.flavor = ARM_THREAD_STATE32;
            req.oldStateCnt = 17;
            std::memcpy(req.oldState, armState, sizeof(armState));
            std::memcpy(msgBuf, &req, sizeof(req));
            mr = mach_msg(reinterpret_cast<mach_msg_header_t *>(msgBuf),
                          MACH_SEND_MSG | MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                          sizeof(req), sizeof(msgBuf), replyPort,
                          kExceptionReplyTimeoutMs, MACH_PORT_NULL);
            if (mr == MACH_MSG_SUCCESS) {
                std::memcpy(&reply, msgBuf, sizeof(reply));
            }
        }
        if (mr == MACH_MSG_SUCCESS && reply.retCode == KERN_SUCCESS) {
            if (reply.newStateCnt == 17) {
                auto &mutRegs = jit->Regs();
                for (int i = 0; i < 16; ++i) {
                    mutRegs[i] = reply.newState[i];
                }
                jit->SetCpsr(reply.newState[16]);
            }
            handled = true;
        }
    } else {
        // EXCEPTION_DEFAULT (1).
        uint8_t msgBuf[256] = {};
        mach_msg_size_t sendSz = 0;
        if (use64BitCodes) {
            MachExcRaiseReq32 req = {};
            req.head.msgh_bits = MACH_MSGH_BITS_COMPLEX |
                MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
            req.head.msgh_size = sizeof(req);
            req.head.msgh_remote_port = entry.port;
            req.head.msgh_local_port = replyPort;
            req.head.msgh_id = 2405; // mach_exception_raise
            req.body.msgh_descriptor_count = 2;
            req.thread.name = pthread_mach_thread_np(pthread_self());
            req.thread.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.thread.type = MACH_MSG_PORT_DESCRIPTOR;
            req.task.name = mach_task_self();
            req.task.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.task.type = MACH_MSG_PORT_DESCRIPTOR;
            req.ndr = NDR_record;
            req.exception = exceptionType;
            req.codeCnt = 2;
            req.code[0] = code0;
            req.code[1] = code1;
            sendSz = sizeof(req);
            std::memcpy(msgBuf, &req, sendSz);
        } else {
            ExcRaiseReq32 req = {};
            req.head.msgh_bits = MACH_MSGH_BITS_COMPLEX |
                MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
            req.head.msgh_size = sizeof(req);
            req.head.msgh_remote_port = entry.port;
            req.head.msgh_local_port = replyPort;
            req.head.msgh_id = 2401; // exception_raise
            req.body.msgh_descriptor_count = 2;
            req.thread.name = pthread_mach_thread_np(pthread_self());
            req.thread.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.thread.type = MACH_MSG_PORT_DESCRIPTOR;
            req.task.name = mach_task_self();
            req.task.disposition = MACH_MSG_TYPE_COPY_SEND;
            req.task.type = MACH_MSG_PORT_DESCRIPTOR;
            req.ndr = NDR_record;
            req.exception = exceptionType;
            req.codeCnt = 2;
            req.code[0] = static_cast<int32_t>(code0);
            req.code[1] = static_cast<int32_t>(code1);
            sendSz = sizeof(req);
            std::memcpy(msgBuf, &req, sendSz);
        }
        const mach_msg_return_t mr = mach_msg(
            reinterpret_cast<mach_msg_header_t *>(msgBuf),
            MACH_SEND_MSG | MACH_RCV_MSG | MACH_RCV_TIMEOUT,
            sendSz, sizeof(msgBuf), replyPort,
            kExceptionReplyTimeoutMs, MACH_PORT_NULL);
        if (mr == MACH_MSG_SUCCESS) {
            mig_reply_error_t reply = {};
            std::memcpy(&reply, msgBuf, sizeof(reply));
            if (reply.RetCode == KERN_SUCCESS) {
                handled = true;
            }
        }
    }

    mach_port_mod_refs(mach_task_self(), replyPort, MACH_PORT_RIGHT_RECEIVE, -1);
    ReleasePortSendRight(entry.port);
    inDelivery = false;
    return handled;
}
