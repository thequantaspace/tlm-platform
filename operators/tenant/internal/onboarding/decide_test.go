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

import "testing"

// ready is a Tenant that is TenantReady with every hook declared and nothing done yet.
func ready(mut ...func(*State)) State {
	s := State{HasProvisionHook: true, HasInviteHook: true, HasStatusHook: true, TenantReady: true}
	for _, m := range mut {
		m(&s)
	}
	return s
}

var (
	passed      = func(s *State) { s.SmokePassed = true }
	provisioned = func(s *State) { s.SmokePassed = false; s.Provisioned = true }
	sent        = func(s *State) { s.InvitationSent = true }
	activated   = func(s *State) { s.Activated = true }
	secretOurs  = func(s *State) { s.Secret = SecretOurs }
	foreign     = func(s *State) { s.Secret = SecretForeign }
	resend      = func(s *State) { s.ResendPending = true }
	noInvite    = func(s *State) { s.HasInviteHook = false }
	noStatus    = func(s *State) { s.HasStatusHook = false }
	notReady    = func(s *State) { s.TenantReady = false }
	recorded    = func(s *State) { s.NotSentRecorded = true }
)

// TestDecide covers every row of design brief sections 4.2 to 4.5.
func TestDecide(t *testing.T) {
	tests := []struct {
		name string
		s    State
		want Action
	}{
		// Step 0: hooks.
		{"a hook conflict stops everything", ready(func(s *State) { s.HookConflict = true }, provisioned), ActHookConflict},
		{"no provisionAdmin hook makes no call", ready(func(s *State) { s.HasProvisionHook = false }), ActNoProvisionHook},
		// Step 1: activation is terminal.
		{"activated: done", ready(provisioned, sent, activated), ActDone},
		{"activated: a remaining Secret goes", ready(provisioned, activated, secretOurs), ActDeleteSecret},
		{"activated: a resend is answered", ready(provisioned, activated, resend, secretOurs), ActResendIgnored},
		{"activated: a foreign Secret no longer matters", ready(provisioned, activated, foreign), ActDone},
		// Step 2: resend.
		{"resend on a pending admin reissues", ready(provisioned, sent, resend), ActResend},
		{"resend before the invite went out reissues too", ready(provisioned, secretOurs, resend), ActResend},
		{"resend before the admin exists is absorbed", ready(resend), ActResendEarly},
		{"resend while not ready is absorbed", ready(notReady, resend), ActResendEarly},
		{"a foreign Secret blocks a resend", ready(provisioned, sent, resend, foreign), ActSecretConflict},
		// Step 3: provisioning.
		{"waits for TenantReady", ready(notReady), ActWaitTenantReady},
		{"waits for TenantReady even with a token stored", ready(notReady, secretOurs), ActWaitTenantReady},
		{"smoke check first", ready(), ActSmokeCheck},
		{"smoke check before using a stored token", ready(secretOurs), ActSmokeCheck},
		{"provision after the smoke check", ready(passed), ActProvision},
		{"a stored token means a previous pass got it", ready(passed, secretOurs), ActMarkProvisioned},
		{"a foreign Secret blocks provisioning", ready(passed, foreign), ActSecretConflict},
		// Step 4: the invitation.
		{"invite once provisioned", ready(provisioned, secretOurs), ActInvite},
		{"a missing Secret is reissued", ready(provisioned), ActReissue},
		{"a missing Secret is reissued without an invite hook too", ready(provisioned, noInvite), ActReissue},
		{"no invite hook: record the hand delivery", ready(provisioned, secretOurs, noInvite), ActInvitationNotSent},
		{"no invite hook, recorded: poll", ready(provisioned, secretOurs, noInvite, recorded), ActPoll},
		{"no invite or status hook, recorded: idle", ready(provisioned, secretOurs, noInvite, noStatus, recorded), ActIdle},
		{"provisioned but not ready again still invites", ready(provisioned, secretOurs, notReady), ActInvite},
		// Step 4d and 5.
		{"sent: delete the Secret", ready(provisioned, sent, secretOurs), ActDeleteSecret},
		{"sent: poll", ready(provisioned, sent), ActPoll},
		{"sent without a status hook: idle", ready(provisioned, sent, noStatus), ActIdle},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := Decide(tc.s); got != tc.want {
				t.Errorf("Decide(%+v) = %s, want %s", tc.s, got, tc.want)
			}
		})
	}
}
