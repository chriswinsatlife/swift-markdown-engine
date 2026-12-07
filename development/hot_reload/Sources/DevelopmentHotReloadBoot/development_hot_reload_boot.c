#include "development_hot_reload_boot.h"
#include <stdlib.h>

__attribute__((constructor)) static void development_hot_reload_boot(void) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    development_hot_reload_start();
}
