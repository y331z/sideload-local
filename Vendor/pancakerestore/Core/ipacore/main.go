package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"unsafe"
)

func main() {}

//export PRInit
func PRInit(config *C.char) *C.char {
	return respond(func() (any, error) {
		var cfg initConfig
		if err := json.Unmarshal([]byte(C.GoString(config)), &cfg); err != nil {
			return nil, err
		}

		if err := initialise(cfg); err != nil {
			logError("Start-up failed: %v", err)

			return nil, err
		}

		logInfo("PancakeRestore core started")

		return nil, nil
	})
}

//export PRNewOperation
func PRNewOperation() C.longlong {
	return C.longlong(operations.create())
}

//export PRCancel
func PRCancel(op C.longlong) {
	operations.cancel(int64(op))
}

//export PRProgress
func PRProgress(op C.longlong) *C.char {
	data, _ := json.Marshal(operations.progress(int64(op)))

	return C.CString(string(data))
}

//export PRCall
func PRCall(op C.longlong, method *C.char, arguments *C.char) *C.char {
	id := int64(op)
	defer operations.finish(id)

	name := C.GoString(method)
	raw := []byte(C.GoString(arguments))

	return respond(func() (any, error) {
		return dispatch(id, name, raw)
	})
}

//export PRLogs
func PRLogs(after C.longlong) *C.char {
	data, err := json.Marshal(logs.since(int64(after)))
	if err != nil {
		data = []byte("[]")
	}

	return C.CString(string(data))
}

//export PRFree
func PRFree(pointer *C.char) {
	C.free(unsafe.Pointer(pointer))
}

type response struct {
	OK     bool           `json:"ok"`
	Result any            `json:"result,omitempty"`
	Error  *responseError `json:"error,omitempty"`
}

type responseError struct {
	Kind    string `json:"kind"`
	Message string `json:"message"`
}

func respond(work func() (any, error)) *C.char {
	var out response

	func() {
		defer func() {
			if recovered := recover(); recovered != nil {
				out = response{Error: &responseError{Kind: "internal", Message: "internal error in ipatool core"}}
			}
		}()

		result, err := work()
		if err != nil {
			out = response{Error: classify(err)}

			return
		}

		out = response{OK: true, Result: result}
	}()

	data, err := json.Marshal(out)
	if err != nil {
		data = []byte(`{"ok":false,"error":{"kind":"internal","message":"could not encode response"}}`)
	}

	return C.CString(string(data))
}
