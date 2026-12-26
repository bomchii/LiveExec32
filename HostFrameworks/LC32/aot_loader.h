// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct LC32AotModuleHeader;

bool LC32AotTryLoadFromExecutablePath(const char *execPath);
bool LC32AotVerifyMappedBase(uint32_t mappedBase);
const struct LC32AotModuleHeader *LC32AotGetActiveModule(void);
uint32_t LC32AotGetActiveImageBase(void);
bool LC32AotIsActive(void);
void LC32AotReset(void);

#ifdef __cplusplus
}
#endif
