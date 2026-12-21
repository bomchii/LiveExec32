#pragma once

#include <stdbool.h>
#include <stdint.h>

struct LC32GuestBlockCallbackArgument;

#ifdef __cplusplus
extern "C" {
#endif

uint64_t LC32CreateHostBlock(uint32_t guest_block);
uint64_t LC32CreateHostBlockWithSignatureHint(
    uint32_t guest_block, const char *signature_hint);
bool LC32SubmitTypedGuestSelectorCallback(
    uint32_t guestSelf,
    uint32_t guestSelector,
    uint32_t guestObjCMsgSend,
    uint32_t resultKind,
    const struct LC32GuestBlockCallbackArgument *arguments,
    uint32_t argumentCount,
    uint64_t *resultOut);

#ifdef __cplusplus
}
#endif
