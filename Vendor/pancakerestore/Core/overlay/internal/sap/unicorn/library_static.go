//go:build ios && pancakerestore_static

package unicorn

/*
#include <stdint.h>
#include <unicorn/unicorn.h>

static int pancakerestore_uc_ctl(uintptr_t engine, uint32_t control, uint32_t value) {
    return uc_ctl((uc_engine *)engine, (uc_control_type)control, value);
}

static uintptr_t pancakerestore_uc_symbol(int index) {
    switch (index) {
        case 0: return (uintptr_t)uc_version;
        case 1: return (uintptr_t)uc_open;
        case 2: return (uintptr_t)uc_close;
        case 3: return (uintptr_t)uc_query;
        case 4: return (uintptr_t)pancakerestore_uc_ctl;
        case 5: return (uintptr_t)uc_strerror;
        case 6: return (uintptr_t)uc_mem_map;
        case 7: return (uintptr_t)uc_mem_unmap;
        case 8: return (uintptr_t)uc_mem_read;
        case 9: return (uintptr_t)uc_mem_write;
        case 10: return (uintptr_t)uc_reg_read;
        case 11: return (uintptr_t)uc_reg_write;
        case 12: return (uintptr_t)uc_emu_start;
        case 13: return (uintptr_t)uc_emu_stop;
        case 14: return (uintptr_t)uc_hook_add;
        case 15: return (uintptr_t)uc_hook_del;
        default: return 0;
    }
}
*/
import "C"

import (
	"context"
	"fmt"
)

var staticSymbols = []string{
	"uc_version", "uc_open", "uc_close", "uc_query", "uc_ctl", "uc_strerror",
	"uc_mem_map", "uc_mem_unmap", "uc_mem_read", "uc_mem_write",
	"uc_reg_read", "uc_reg_write", "uc_emu_start", "uc_emu_stop", "uc_hook_add", "uc_hook_del",
}

func openLibrary(ctx context.Context) (library, error) {
	if err := ctx.Err(); err != nil {
		return library{}, fmt.Errorf("load Unicorn library: %w", err)
	}

	addresses := make(map[string]uintptr, len(staticSymbols))
	for index, name := range staticSymbols {
		addresses[name] = uintptr(C.pancakerestore_uc_symbol(C.int(index)))
	}

	return library{
		close:  func() error { return nil },
		lookup: func(name string) uintptr { return addresses[name] },
	}, nil
}

func resolveSymbol(_ uintptr, name string) uintptr {
	for index, symbol := range staticSymbols {
		if symbol == name {
			return uintptr(C.pancakerestore_uc_symbol(C.int(index)))
		}
	}

	return 0
}
