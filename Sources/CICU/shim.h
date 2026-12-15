#include <stdint.h>

/* ICU's ucal_getWindowsTimeZoneID (unicode/ucal.h is not in the macOS SDK; libicucore exports
   the function unversioned). `status` is an ICU UErrorCode: 0 or negative means success. */
int32_t ucal_getWindowsTimeZoneID(const uint16_t *id, int32_t len, uint16_t *winid,
                                  int32_t winidCapacity, int32_t *status);
