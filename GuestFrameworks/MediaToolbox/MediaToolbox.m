#include <CoreFoundation/CoreFoundation.h>

#define LC32_MT_EXPORT __attribute__((visibility("default")))

/*
 * Minimal guest compatibility stub for MediaToolbox.
 * Exports format-reader registration as a safe no-op.
 * Compiled under MRC.
 */

LC32_MT_EXPORT
void MTRegisterProfessionalVideoWorkflowFormatReaders(void) {
}
