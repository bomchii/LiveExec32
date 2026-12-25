#pragma once

#include <mach/message.h>

/* The caller owns a buffer of MAX(sendSize, receiveSize, sizeof(header))
 * bytes and completes reply-port/message-ID bookkeeping after this call. */
bool HandleGuestSimpleMachMessage(
    mach_msg_header_t *message, mach_msg_size_t sendSize,
    mach_msg_size_t receiveSize, mach_msg_bits_t requestBits,
    mach_msg_return_t *result);

/* Virtual guest exception ports (task/thread_{set,get,swap}_exception_ports)
 * so Adobe AIR, Mono/Unity, and custom crash handlers can handle ARM32
 * EXC_BAD_ACCESS / EXC_BAD_INSTRUCTION faults without altering host ports. */
bool HandleGuestExceptionPortMessage(
    mach_msg_header_t *message, mach_msg_size_t sendSize,
    mach_msg_size_t receiveSize, mach_msg_bits_t requestBits,
    mach_msg_return_t *result);

namespace Dynarmic { namespace A32 { class Jit; } }
bool DeliverGuestMachException(
    int exceptionType, int64_t code0, int64_t code1,
    Dynarmic::A32::Jit *jit);

/* Reject bootstrap service lookups/check-ins (MIG IDs 402-406) with
 * BOOTSTRAP_UNKNOWN_SERVICE (1102) so guest frameworks fall back cleanly. */
bool HandleGuestBootstrapMachMessage(
    mach_msg_header_t *message, mach_msg_size_t sendSize,
    mach_msg_size_t receiveSize, mach_msg_bits_t requestBits,
    mach_msg_return_t *result);
