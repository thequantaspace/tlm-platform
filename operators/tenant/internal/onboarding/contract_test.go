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
	"errors"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/types"
)

const (
	bodyPending    = `{"state":"pending"}`
	codeForbidden  = "forbidden_client"
	bodyForbidden  = `{"error":"forbidden_client"}`
	codeInvalidTok = "invalid_setup_credential"
	testToken      = "tok-0123456789abcdefghijklmnop"
	testExpires    = "2026-12-16T10:00:00Z"
)

type wantErr int

const (
	noErr wantErr = iota
	rejected
	unavailable
)

func checkErr(t *testing.T, err error, want wantErr, code string) {
	t.Helper()
	switch want {
	case noErr:
		if err != nil {
			t.Fatalf("unexpected error %v", err)
		}
	case rejected:
		var rej *RejectedError
		if !errors.Is(err, ErrRejected) || !errors.As(err, &rej) || rej.Code != code {
			t.Fatalf("got %v, want rejected with code %q", err, code)
		}
	case unavailable:
		if !errors.Is(err, ErrUnavailable) || errors.Is(err, ErrRejected) {
			t.Fatalf("got %v, want unavailable", err)
		}
	}
}

func TestParseProvision(t *testing.T) {
	created := `{"state":"pending","setupToken":"` + testToken + `","setupTokenExpiresAt":"` + testExpires + `"}`
	tests := []struct {
		name   string
		status int
		body   string
		want   ProvisionResponse
		err    wantErr
		code   string
	}{
		{"201 created", 201, created, ProvisionResponse{State: StatePending, SetupToken: testToken, ExpiresAt: testExpires}, noErr, ""},
		{"200 reissue", 200, created, ProvisionResponse{State: StatePending, SetupToken: testToken, ExpiresAt: testExpires}, noErr, ""},
		{"200 replay without a token", 200, bodyPending, ProvisionResponse{State: StatePending}, noErr, ""},
		{"200 active", 200, `{"state":"active"}`, ProvisionResponse{State: StateActive}, noErr, ""},
		{"409 already_active", 409, `{"error":"already_active"}`, ProvisionResponse{State: StateActive}, noErr, ""},
		{"unknown fields are ignored", 201, `{"state":"pending","setupToken":"` + testToken + `","setupTokenExpiresAt":"` + testExpires + `","id":7}`,
			ProvisionResponse{State: StatePending, SetupToken: testToken, ExpiresAt: testExpires}, noErr, ""},
		{"409 email_taken", 409, `{"error":"email_taken"}`, ProvisionResponse{}, rejected, "email_taken"},
		{"422 idempotency_key_reused", 422, `{"error":"idempotency_key_reused"}`, ProvisionResponse{}, rejected, "idempotency_key_reused"},
		{"400 invalid_request", 400, `{"error":"invalid_request"}`, ProvisionResponse{}, rejected, "invalid_request"},
		{"403 forbidden_client", 403, bodyForbidden, ProvisionResponse{}, rejected, codeForbidden},
		{"a 4xx without a body", 404, ``, ProvisionResponse{}, rejected, "unknown"},
		{"an error code that isn't plain is not passed on", 400, `{"error":"Bad <b>admin@example.com</b>"}`, ProvisionResponse{}, rejected, "unknown"},
		{"500", 500, `{"error":"x"}`, ProvisionResponse{}, unavailable, ""},
		{"503", 503, ``, ProvisionResponse{}, unavailable, ""},
		{"302 is never followed", 302, ``, ProvisionResponse{}, unavailable, ""},
		{"201 without a token", 201, bodyPending, ProvisionResponse{}, rejected, "missing_setup_credential"},
		{"a short token", 201, `{"state":"pending","setupToken":"short","setupTokenExpiresAt":"` + testExpires + `"}`, ProvisionResponse{}, rejected, codeInvalidTok},
		{"a token with a space", 201, `{"state":"pending","setupToken":"tok 0123456789abcdef","setupTokenExpiresAt":"` + testExpires + `"}`, ProvisionResponse{}, rejected, codeInvalidTok},
		{"a token too long", 201, `{"state":"pending","setupToken":"` + strings.Repeat("a", 513) + `","setupTokenExpiresAt":"` + testExpires + `"}`, ProvisionResponse{}, rejected, codeInvalidTok},
		{"a bad expiry", 201, `{"state":"pending","setupToken":"` + testToken + `","setupTokenExpiresAt":"tomorrow"}`, ProvisionResponse{}, rejected, "invalid_expiry"},
		{"an unknown state", 200, `{"state":"locked"}`, ProvisionResponse{}, rejected, "invalid_state"},
		{"not JSON", 200, `<html>`, ProvisionResponse{}, rejected, codeInvalidResponse},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseProvision(tc.status, []byte(tc.body))
			checkErr(t, err, tc.err, tc.code)
			if got != tc.want {
				t.Errorf("got %+v, want %+v", got, tc.want)
			}
		})
	}
}

func TestParseInvite(t *testing.T) {
	tests := []struct {
		name   string
		status int
		body   string
		dup    bool
		err    wantErr
		code   string
	}{
		{"202 sent", 202, `{"status":"sent"}`, false, noErr, ""},
		{"200 duplicate", 200, `{"status":"duplicate"}`, true, noErr, ""},
		{"200 without duplicate breaks the contract", 200, `{}`, false, rejected, codeInvalidResponse},
		{"502 smtp_unavailable", 502, `{"error":"smtp_unavailable"}`, false, unavailable, ""},
		{"400", 400, `{"error":"invalid_request"}`, false, rejected, "invalid_request"},
		{"403", 403, bodyForbidden, false, rejected, codeForbidden},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseInvite(tc.status, []byte(tc.body))
			checkErr(t, err, tc.err, tc.code)
			if got.Duplicate != tc.dup {
				t.Errorf("duplicate = %v, want %v", got.Duplicate, tc.dup)
			}
		})
	}
}

func TestParseAdminStatus(t *testing.T) {
	tests := []struct {
		name   string
		status int
		body   string
		want   AdminState
		err    wantErr
		code   string
	}{
		{"pending", 200, bodyPending, StatePending, noErr, ""},
		{"active", 200, `{"state":"active"}`, StateActive, noErr, ""},
		{"404 is unavailable: we ask only after provisioning", 404, `{"error":"not_found"}`, "", unavailable, ""},
		{"an unknown state", 200, `{"state":"gone"}`, "", rejected, codeInvalidResponse},
		{"403", 403, bodyForbidden, "", rejected, codeForbidden},
		{"500", 500, ``, "", unavailable, ""},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseAdminStatus(tc.status, []byte(tc.body))
			checkErr(t, err, tc.err, tc.code)
			if got != tc.want {
				t.Errorf("got %q, want %q", got, tc.want)
			}
		})
	}
}

func TestKeysAndLink(t *testing.T) {
	const uid = types.UID("0b7c5e1a-2d3f-4a5b-8c9d-0e1f2a3b4c5d")
	if got := ProvisionKey(uid); got != "tlm-admin-"+string(uid) {
		t.Errorf("ProvisionKey = %q", got)
	}
	k1, k2 := InviteKey(uid, testToken), InviteKey(uid, testToken+"x")
	// SHA-256 of testToken, first 16 hex characters.
	if want := "tlm-invite-" + string(uid) + "-"; !strings.HasPrefix(k1, want) || len(k1) != len(want)+16 {
		t.Errorf("InviteKey = %q", k1)
	}
	if k1 != InviteKey(uid, testToken) || k1 == k2 {
		t.Errorf("InviteKey must be a function of the token: %q %q", k1, k2)
	}
	if strings.Contains(k1, testToken) {
		t.Errorf("InviteKey carries the token")
	}
	if got := SetupLink("acme.tenants.example.test", "/start", "a+b/c=="); got != "https://acme.tenants.example.test/start?token=a%2Bb%2Fc%3D%3D" {
		t.Errorf("SetupLink = %q", got)
	}
	long := strings.Repeat("r", 300)
	if got := resendValue(long); !strings.HasPrefix(got, "sha256:") || len(got) > maxResendValue || got != resendValue(long) {
		t.Errorf("resendValue(long) = %q", got)
	}
	if got := resendValue("2026-12-14"); got != "2026-12-14" {
		t.Errorf("resendValue = %q", got)
	}
}
