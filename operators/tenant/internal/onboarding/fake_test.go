/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package onboarding

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"sync"
	"sync/atomic"

	"sigs.k8s.io/controller-runtime/pkg/client"
)

// fakeApp is the app's persisted state, shared by every manager of one test, so a restarted
// operator sees only what a real app would remember.
type fakeApp struct {
	mu       sync.Mutex
	admins   map[string]*fakeAdmin // by provision key
	sentKeys map[string]bool
	calls    []hookCall
	emails   int
	tokens   int

	// smokeErr, provisionErrs and inviteErrs fail calls before they touch the app; each queued
	// error is used once.
	smokeErr      error
	provisionErrs []error
	inviteErrs    []error
}

type fakeAdmin struct {
	email string
	state AdminState
	token string
}

// hookCall is one call the fake answered, in order.
type hookCall struct {
	step      string
	key       string
	setupURL  string
	email     string
	duplicate bool
	reissue   bool
}

func newApp() *fakeApp {
	return &fakeApp{admins: map[string]*fakeAdmin{}, sentKeys: map[string]bool{}}
}

func (a *fakeApp) issue() string {
	a.tokens++
	return fmt.Sprintf("tok-%04d-0123456789abcdef", a.tokens)
}

func (a *fakeApp) count(step string) int {
	a.mu.Lock()
	defer a.mu.Unlock()
	n := 0
	for _, c := range a.calls {
		if c.step == step {
			n++
		}
	}
	return n
}

func (a *fakeApp) callsOf(step string) []hookCall {
	a.mu.Lock()
	defer a.mu.Unlock()
	return slices.DeleteFunc(slices.Clone(a.calls), func(c hookCall) bool { return c.step != step })
}

func (a *fakeApp) sent() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.emails
}

func (a *fakeApp) adminCount() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.admins)
}

// liveToken is the one token the app accepts for key: every reissue invalidates the earlier ones.
func (a *fakeApp) liveToken(key string) string {
	a.mu.Lock()
	defer a.mu.Unlock()
	if ad := a.admins[key]; ad != nil {
		return ad.token
	}
	return ""
}

// activate is the admin completing setup.
func (a *fakeApp) activate(key string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.admins[key].state = StateActive
	a.admins[key].token = ""
}

func (a *fakeApp) setSmokeErr(err error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.smokeErr = err
}

func (a *fakeApp) failProvision(errs ...error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.provisionErrs = append(a.provisionErrs, errs...)
}

func (a *fakeApp) failInvite(errs ...error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.inviteErrs = append(a.inviteErrs, errs...)
}

func pop(errs *[]error) error {
	if len(*errs) == 0 {
		return nil
	}
	err := (*errs)[0]
	*errs = (*errs)[1:]
	return err
}

var errCrashed = errors.New("the operator crashed")

// crash is one manager's life: once tripped, every hook call and every write of that manager fails,
// as if the process had died at that point.
type crash struct{ tripped atomic.Bool }

func (c *crash) trip() { c.tripped.Store(true) }

func (c *crash) check() error {
	if c.tripped.Load() {
		return errCrashed
	}
	return nil
}

// fakeHooks is one manager's view of the app. after* run once the app recorded a call, so a test
// can crash the operator between a call's success and the write that records it.
type fakeHooks struct {
	app            *fakeApp
	crash          *crash
	afterProvision func()
	beforeInvite   func()
}

var _ HookClient = &fakeHooks{}

func (f *fakeHooks) SmokeCheck(context.Context, string, string) error {
	if err := f.crash.check(); err != nil {
		return err
	}
	f.app.mu.Lock()
	defer f.app.mu.Unlock()
	f.app.calls = append(f.app.calls, hookCall{step: stepSmokeCheck})
	return f.app.smokeErr
}

func (f *fakeHooks) Provision(_ context.Context, _ Target, req ProvisionRequest, key string) (ProvisionResponse, error) {
	if err := f.crash.check(); err != nil {
		return ProvisionResponse{}, err
	}
	resp, err := f.provision(req, key)
	if err == nil && f.afterProvision != nil {
		f.afterProvision()
	}
	if err := f.crash.check(); err != nil {
		return ProvisionResponse{}, err
	}
	return resp, err
}

func (f *fakeHooks) provision(req ProvisionRequest, key string) (ProvisionResponse, error) {
	a := f.app
	a.mu.Lock()
	defer a.mu.Unlock()
	a.calls = append(a.calls, hookCall{step: stepProvision, key: key, reissue: req.Reissue})
	if err := pop(&a.provisionErrs); err != nil {
		return ProvisionResponse{}, err
	}
	ad := a.admins[key]
	switch {
	case ad == nil:
		ad = &fakeAdmin{email: req.Email, state: StatePending, token: a.issue()}
		a.admins[key] = ad
		return ProvisionResponse{State: StatePending, SetupToken: ad.token, ExpiresAt: testExpires}, nil
	case ad.email != req.Email:
		return ProvisionResponse{}, &RejectedError{Status: 422, Code: "idempotency_key_reused"}
	case ad.state == StateActive:
		return ProvisionResponse{State: StateActive}, nil
	case req.Reissue:
		ad.token = a.issue()
		return ProvisionResponse{State: StatePending, SetupToken: ad.token, ExpiresAt: testExpires}, nil
	}
	return ProvisionResponse{State: StatePending}, nil
}

func (f *fakeHooks) Invite(_ context.Context, _ Target, req InviteRequest, key string) (InviteResponse, error) {
	if f.beforeInvite != nil {
		f.beforeInvite()
	}
	if err := f.crash.check(); err != nil {
		return InviteResponse{}, err
	}
	a := f.app
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := pop(&a.inviteErrs); err != nil {
		a.calls = append(a.calls, hookCall{step: stepInvite, key: key, setupURL: req.SetupURL, email: req.Email})
		return InviteResponse{}, err
	}
	dup := a.sentKeys[key]
	a.calls = append(a.calls, hookCall{step: stepInvite, key: key, setupURL: req.SetupURL, email: req.Email, duplicate: dup})
	if !dup {
		a.sentKeys[key] = true
		a.emails++
	}
	return InviteResponse{Duplicate: dup}, nil
}

func (f *fakeHooks) AdminStatus(_ context.Context, _ Target, key string) (AdminState, error) {
	if err := f.crash.check(); err != nil {
		return "", err
	}
	a := f.app
	a.mu.Lock()
	defer a.mu.Unlock()
	a.calls = append(a.calls, hookCall{step: stepAdminStatus, key: key})
	if ad := a.admins[key]; ad != nil {
		return ad.state, nil
	}
	return "", &UnavailableError{Status: 404, Class: "admin not found"}
}

// faultClient is a manager's client, cut off once its crash trips. fault, when set, sees every write
// first and may trip the crash or return an error of its own.
type faultClient struct {
	client.Client
	crash *crash
	fault func(op string, obj client.Object) error
}

func (c *faultClient) before(op string, obj client.Object) error {
	if err := c.crash.check(); err != nil {
		return err
	}
	if c.fault != nil {
		if err := c.fault(op, obj); err != nil {
			return err
		}
	}
	return c.crash.check()
}

func (c *faultClient) Create(ctx context.Context, obj client.Object, opts ...client.CreateOption) error {
	if err := c.before("create", obj); err != nil {
		return err
	}
	return c.Client.Create(ctx, obj, opts...)
}

func (c *faultClient) Patch(ctx context.Context, obj client.Object, p client.Patch, opts ...client.PatchOption) error {
	if err := c.before("patch", obj); err != nil {
		return err
	}
	return c.Client.Patch(ctx, obj, p, opts...)
}

func (c *faultClient) Delete(ctx context.Context, obj client.Object, opts ...client.DeleteOption) error {
	if err := c.before("delete", obj); err != nil {
		return err
	}
	return c.Client.Delete(ctx, obj, opts...)
}

func (c *faultClient) Status() client.SubResourceWriter {
	return &faultStatus{SubResourceWriter: c.Client.Status(), c: c}
}

type faultStatus struct {
	client.SubResourceWriter
	c *faultClient
}

func (s *faultStatus) Patch(ctx context.Context, obj client.Object, p client.Patch, opts ...client.SubResourcePatchOption) error {
	if err := s.c.before("status", obj); err != nil {
		return err
	}
	return s.SubResourceWriter.Patch(ctx, obj, p, opts...)
}

func (a *fakeApp) total() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.calls)
}
