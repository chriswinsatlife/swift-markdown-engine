#include "development_hot_reload_boot.h"

__attribute__((constructor)) static void development_hot_reload_boot(void) {
    development_hot_reload_start();
}
