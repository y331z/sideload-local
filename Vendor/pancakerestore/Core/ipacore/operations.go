package main

import (
	"context"
	"sync"
	"sync/atomic"
)

type Progress struct {
	Phase string `json:"phase"`
	Done  int64  `json:"done"`
	Total int64  `json:"total"`
}

type operation struct {
	ctx    context.Context
	cancel context.CancelFunc
	mu     sync.Mutex
	state  Progress
	poll   func() (int64, int64)
}

type operationTable struct {
	mu   sync.Mutex
	next atomic.Int64
	ops  map[int64]*operation
}

var operations = &operationTable{ops: map[int64]*operation{}}

func (t *operationTable) create() int64 {
	id := t.next.Add(1)
	ctx, cancel := context.WithCancel(context.Background())

	t.mu.Lock()
	t.ops[id] = &operation{ctx: ctx, cancel: cancel, state: Progress{Phase: "queued"}}
	t.mu.Unlock()

	return id
}

func (t *operationTable) get(id int64) *operation {
	t.mu.Lock()
	defer t.mu.Unlock()

	return t.ops[id]
}

func (t *operationTable) context(id int64) context.Context {
	if op := t.get(id); op != nil {
		return op.ctx
	}

	return context.Background()
}

func (t *operationTable) cancel(id int64) {
	if op := t.get(id); op != nil {
		op.cancel()
	}
}

func (t *operationTable) finish(id int64) {
	t.mu.Lock()
	op := t.ops[id]
	delete(t.ops, id)
	t.mu.Unlock()

	if op != nil {
		op.cancel()
	}
}

func (t *operationTable) setPhase(id int64, phase string) {
	if op := t.get(id); op != nil {
		op.mu.Lock()
		op.state = Progress{Phase: phase}
		op.poll = nil
		op.mu.Unlock()
	}
}

func (t *operationTable) setProgress(id int64, phase string, done, total int64) {
	if op := t.get(id); op != nil {
		op.mu.Lock()
		op.state = Progress{Phase: phase, Done: done, Total: total}
		op.poll = nil
		op.mu.Unlock()
	}
}

func (t *operationTable) track(id int64, phase string, poll func() (int64, int64)) {
	if op := t.get(id); op != nil {
		op.mu.Lock()
		op.state = Progress{Phase: phase}
		op.poll = poll
		op.mu.Unlock()
	}
}

func (t *operationTable) progress(id int64) Progress {
	op := t.get(id)
	if op == nil {
		return Progress{Phase: "idle"}
	}

	op.mu.Lock()
	defer op.mu.Unlock()

	state := op.state
	if op.poll != nil {
		state.Done, state.Total = op.poll()
	}

	return state
}
