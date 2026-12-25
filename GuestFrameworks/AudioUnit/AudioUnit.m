/*
 * Clean-room AudioUnit compatibility umbrella.
 * AudioUnit symbols are re-exported from AudioToolbox via AudioUnit_LDFLAGS
 * in GuestMakefile/Makefile.
 */
__attribute__((visibility("default")))
const int LC32AudioUnitReexportVersion = 1;
