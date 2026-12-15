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
	"encoding/json"
	"fmt"
	"net/http"
	"time"
)

// This file maps the responses of the onboarding contract, version 1, to results and errors.

const (
	codeAlreadyActive   = "already_active"
	codeInvalidResponse = "invalid_response"
	minTokenLength      = 16
	maxTokenLength      = 512
)

type provisionBody struct {
	State               AdminState `json:"state"`
	SetupToken          string     `json:"setupToken"`
	SetupTokenExpiresAt string     `json:"setupTokenExpiresAt"`
	Error               string     `json:"error"`
}

func parseProvision(status int, raw []byte) (ProvisionResponse, error) {
	var b provisionBody
	decodeErr := json.Unmarshal(raw, &b)
	switch {
	case status == http.StatusConflict && decodeErr == nil && b.Error == codeAlreadyActive:
		return ProvisionResponse{State: StateActive}, nil
	case status != http.StatusOK && status != http.StatusCreated:
		return ProvisionResponse{}, statusError(status, b.Error)
	case decodeErr != nil:
		return ProvisionResponse{}, &RejectedError{Status: status, Code: codeInvalidResponse}
	}
	switch b.State {
	case StateActive:
		return ProvisionResponse{State: StateActive}, nil
	case StatePending:
	default:
		return ProvisionResponse{}, &RejectedError{Status: status, Code: "invalid_state"}
	}
	if b.SetupToken == "" {
		if status == http.StatusCreated {
			return ProvisionResponse{}, &RejectedError{Status: status, Code: "missing_setup_credential"}
		}
		return ProvisionResponse{State: StatePending}, nil
	}
	if !validToken(b.SetupToken) {
		return ProvisionResponse{}, &RejectedError{Status: status, Code: "invalid_setup_credential"}
	}
	if _, err := time.Parse(time.RFC3339, b.SetupTokenExpiresAt); err != nil {
		return ProvisionResponse{}, &RejectedError{Status: status, Code: "invalid_expiry"}
	}
	return ProvisionResponse{State: StatePending, SetupToken: b.SetupToken, ExpiresAt: b.SetupTokenExpiresAt}, nil
}

type inviteBody struct {
	Status string `json:"status"`
	Error  string `json:"error"`
}

func parseInvite(status int, raw []byte) (InviteResponse, error) {
	var b inviteBody
	_ = json.Unmarshal(raw, &b)
	switch {
	case status == http.StatusAccepted:
		return InviteResponse{}, nil
	case status == http.StatusOK && b.Status == "duplicate":
		return InviteResponse{Duplicate: true}, nil
	case status == http.StatusOK:
		return InviteResponse{}, &RejectedError{Status: status, Code: codeInvalidResponse}
	}
	return InviteResponse{}, statusError(status, b.Error)
}

func parseAdminStatus(status int, raw []byte) (AdminState, error) {
	var b provisionBody
	decodeErr := json.Unmarshal(raw, &b)
	switch {
	case status == http.StatusNotFound:
		// We ask only after provisioning, so the app must know the admin: it may be restoring.
		return "", &UnavailableError{Status: status, Class: "admin not found"}
	case status != http.StatusOK:
		return "", statusError(status, b.Error)
	case decodeErr != nil || (b.State != StatePending && b.State != StateActive):
		return "", &RejectedError{Status: status, Code: codeInvalidResponse}
	}
	return b.State, nil
}

// statusError maps a non-success status: 5xx is unavailable, 4xx rejected with the app's code.
func statusError(status int, code string) error {
	if status >= 500 || status < 400 {
		return &UnavailableError{Status: status, Class: fmt.Sprintf("status %d", status)}
	}
	if !validCode(code) {
		code = "unknown"
	}
	return &RejectedError{Status: status, Code: code}
}

// validCode keeps an app's error code short and plain, since it goes into conditions and logs.
func validCode(code string) bool {
	if code == "" || len(code) > 64 {
		return false
	}
	for _, r := range code {
		if (r < 'a' || r > 'z') && (r < '0' || r > '9') && r != '_' && r != '-' {
			return false
		}
	}
	return true
}

// validToken accepts an opaque token of 16 to 512 printable ASCII characters.
func validToken(tok string) bool {
	if len(tok) < minTokenLength || len(tok) > maxTokenLength {
		return false
	}
	for i := range len(tok) {
		if tok[i] < 0x21 || tok[i] > 0x7e {
			return false
		}
	}
	return true
}
