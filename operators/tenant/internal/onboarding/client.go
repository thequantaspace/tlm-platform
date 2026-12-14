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

// Package onboarding bootstraps a Tenant's first administrator through the onboarding hooks its
// ServiceBlueprints declare (TP reconcile step 8). It speaks TLM's onboarding contract, version 1,
// and names no app, endpoint or Secret of its own beyond tlm-admin-invite.
package onboarding

import (
	"context"
	"errors"
	"fmt"
	"net/url"
)

// Target is a hook on one blueprint's Service in a tenant namespace. The Service is named after
// the blueprint.
type Target struct {
	Blueprint string
	Namespace string
	Path      string
	Port      int32
}

// Host is the Service's DNS name, which its certificate carries.
func (t Target) Host() string { return t.Blueprint + "." + t.Namespace + ".svc" }

// URL is the hook's address, with an optional query.
func (t Target) URL(query url.Values) string {
	u := url.URL{Scheme: schemeHTTPS, Host: fmt.Sprintf("%s:%d", t.Host(), t.Port), Path: t.Path}
	if len(query) > 0 {
		u.RawQuery = query.Encode()
	}
	return u.String()
}

// AdminState is the administrator's account state in the app.
type AdminState string

const (
	StatePending AdminState = "pending"
	StateActive  AdminState = "active"
)

// ProvisionRequest is the provisionAdmin body. Fields are the blueprint's literal fields; TLM's own
// fields win over them.
type ProvisionRequest struct {
	FirstName, LastName, Email string
	Reissue                    bool
	Fields                     map[string]string
}

// ProvisionResponse is what provisionAdmin answered. SetupToken is set only on creation or reissue.
type ProvisionResponse struct {
	State      AdminState
	SetupToken string
	ExpiresAt  string
}

// InviteRequest is the inviteAdmin body.
type InviteRequest struct {
	Email, FirstName, LastName string
	TenantURL, SetupURL        string
	ExpiresAt                  string
}

// InviteResponse says whether the app had already sent this invitation.
type InviteResponse struct {
	Duplicate bool
}

// HookClient calls onboarding hooks and the smoke check. Implementations never log or return a
// request body, a token or a response body.
type HookClient interface {
	Provision(ctx context.Context, t Target, req ProvisionRequest, key string) (ProvisionResponse, error)
	Invite(ctx context.Context, t Target, req InviteRequest, key string) (InviteResponse, error)
	AdminStatus(ctx context.Context, t Target, key string) (AdminState, error)
	// SmokeCheck sends GET https://<host><path> through the Gateway and succeeds on HTTP 200.
	SmokeCheck(ctx context.Context, host, path string) error
}

var (
	// ErrRejected is a 4xx answer, or a 2xx answer that breaks the contract: only a person can fix it.
	ErrRejected = errors.New("rejected")
	// ErrUnavailable is a dial, TLS or timeout failure, or a 5xx answer: a retry may succeed.
	ErrUnavailable = errors.New("unavailable")
)

// RejectedError carries the HTTP status and the app's error code.
type RejectedError struct {
	Status int
	Code   string
}

func (e *RejectedError) Error() string {
	if e.Status == 0 {
		return "rejected: " + e.Code
	}
	return fmt.Sprintf("rejected with %d %s", e.Status, e.Code)
}

func (e *RejectedError) Is(target error) bool { return target == ErrRejected }

// UnavailableError carries the failure class, such as "timeout" or "status 503". Never a URL or body.
type UnavailableError struct {
	Status int
	Class  string
}

func (e *UnavailableError) Error() string { return "unavailable: " + e.Class }

func (e *UnavailableError) Is(target error) bool { return target == ErrUnavailable }

// StatusOf returns the HTTP status in err, or 0.
func StatusOf(err error) int {
	if rej, ok := errors.AsType[*RejectedError](err); ok {
		return rej.Status
	}
	if un, ok := errors.AsType[*UnavailableError](err); ok {
		return un.Status
	}
	return 0
}

// resultOf is the metric and log result of a hook call.
func resultOf(err error) string {
	switch {
	case err == nil:
		return resultSuccess
	case errors.Is(err, ErrRejected):
		return resultRejected
	default:
		return resultUnavailable
	}
}

const schemeHTTPS = "https"

const (
	resultSuccess     = "success"
	resultRejected    = "rejected"
	resultUnavailable = "unavailable"
)
