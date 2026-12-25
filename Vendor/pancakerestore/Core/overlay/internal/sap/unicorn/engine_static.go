package unicorn

import "github.com/ebitengine/purego"

func (e *Engine) registerStatic(lookup func(string) uintptr) {
	purego.RegisterFunc(&e.api.version, lookup("uc_version"))
	purego.RegisterFunc(&e.api.open, lookup("uc_open"))
	purego.RegisterFunc(&e.api.close, lookup("uc_close"))
	purego.RegisterFunc(&e.api.query, lookup("uc_query"))
	purego.RegisterFunc(&e.api.ctl, lookup("uc_ctl"))
	purego.RegisterFunc(&e.api.strerror, lookup("uc_strerror"))
	purego.RegisterFunc(&e.api.memMap, lookup("uc_mem_map"))
	purego.RegisterFunc(&e.api.memUnmap, lookup("uc_mem_unmap"))
	purego.RegisterFunc(&e.api.memRead, lookup("uc_mem_read"))
	purego.RegisterFunc(&e.api.memWrite, lookup("uc_mem_write"))
	purego.RegisterFunc(&e.api.regRead, lookup("uc_reg_read"))
	purego.RegisterFunc(&e.api.regWrite, lookup("uc_reg_write"))
	purego.RegisterFunc(&e.api.emuStart, lookup("uc_emu_start"))
	purego.RegisterFunc(&e.api.emuStop, lookup("uc_emu_stop"))
	purego.RegisterFunc(&e.api.hookAdd, lookup("uc_hook_add"))
	purego.RegisterFunc(&e.api.hookDel, lookup("uc_hook_del"))

	if is64Bit {
		e.api.fnQuery = lookup("uc_query")
		e.api.fnMemMap = lookup("uc_mem_map")
		e.api.fnMemUnmap = lookup("uc_mem_unmap")
		e.api.fnMemRead = lookup("uc_mem_read")
		e.api.fnMemWrite = lookup("uc_mem_write")
		e.api.fnRegRead = lookup("uc_reg_read")
		e.api.fnRegWrite = lookup("uc_reg_write")
		e.api.fnEmuStart = lookup("uc_emu_start")
		e.api.fnEmuStop = lookup("uc_emu_stop")
	}
}
