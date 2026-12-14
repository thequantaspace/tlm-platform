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

// SecretState is what the tenant namespace holds under the invite Secret's name.
type SecretState int

const (
	// SecretAbsent: no Secret, or one of ours without a token.
	SecretAbsent SecretState = iota
	// SecretOurs: a Secret this Tenant controls, holding a token.
	SecretOurs
	// SecretForeign: a Secret another owner controls.
	SecretForeign
)

// State is everything the next step depends on. All of it is persisted (the Tenant, the invite
// Secret, the catalog) except SmokePassed, which holds for one pass only.
type State struct {
	HookConflict     bool
	HasProvisionHook bool
	HasInviteHook    bool
	HasStatusHook    bool

	Provisioned    bool
	InvitationSent bool
	Activated      bool
	// ResendPending: the resend annotation has a value status.inviteResendHandled doesn't record.
	ResendPending bool
	// NotSentRecorded: the AdminProvisioned reason is already InvitationNotSent.
	NotSentRecorded bool

	TenantReady bool
	SmokePassed bool
	Secret      SecretState
}

// Action is the next step of the bootstrap.
type Action string

// Actions. Each Reconcile pass runs actions until it reaches one that ends the pass.
const (
	ActHookConflict      Action = "HookConflict"
	ActNoProvisionHook   Action = "NoProvisionHook"
	ActResendIgnored     Action = "ResendIgnored"
	ActResendEarly       Action = "ResendEarly"
	ActResend            Action = "Resend"
	ActSecretConflict    Action = "SecretConflict"
	ActWaitTenantReady   Action = "WaitTenantReady"
	ActSmokeCheck        Action = "SmokeCheck"
	ActMarkProvisioned   Action = "MarkProvisioned"
	ActProvision         Action = "Provision"
	ActReissue           Action = "Reissue"
	ActInvitationNotSent Action = "InvitationNotSent"
	ActInvite            Action = "Invite"
	ActDeleteSecret      Action = "DeleteSecret"
	ActPoll              Action = "Poll"
	ActDone              Action = "Done"
	ActIdle              Action = "Idle"
)

// endsPass lists the actions after which a pass stops, whatever their outcome.
var endsPass = map[Action]bool{
	ActHookConflict: true, ActNoProvisionHook: true, ActSecretConflict: true, ActWaitTenantReady: true,
	ActPoll: true, ActDone: true, ActIdle: true,
}

// Decide returns the next step. It is the whole bootstrap order of design brief section 4.2.
func Decide(s State) Action {
	switch {
	case s.HookConflict:
		return ActHookConflict
	case !s.HasProvisionHook:
		return ActNoProvisionHook
	case s.Activated:
		return decideActivated(s)
	case s.Secret == SecretForeign:
		return ActSecretConflict
	case s.ResendPending && !s.Provisioned:
		// The first invitation is still to come, so a resend asks for nothing more.
		return ActResendEarly
	case s.ResendPending:
		return ActResend
	case !s.Provisioned:
		return decideProvision(s)
	case !s.InvitationSent:
		if a, ok := decideInvite(s); ok {
			return a
		}
	case s.Secret == SecretOurs:
		return ActDeleteSecret
	}
	if s.HasStatusHook {
		return ActPoll
	}
	return ActIdle
}

// decideActivated: activation is terminal. A remaining Secret goes, and a resend is answered.
func decideActivated(s State) Action {
	switch {
	case s.ResendPending:
		return ActResendIgnored
	case s.Secret == SecretOurs:
		return ActDeleteSecret
	}
	return ActDone
}

func decideProvision(s State) Action {
	switch {
	case !s.TenantReady:
		return ActWaitTenantReady
	case !s.SmokePassed:
		return ActSmokeCheck
	case s.Secret == SecretOurs:
		// A previous pass got the token and stopped before recording it.
		return ActMarkProvisioned
	}
	return ActProvision
}

// decideInvite returns false when there's nothing to send: the hand-delivery Secret is recorded.
func decideInvite(s State) (Action, bool) {
	switch {
	case s.Secret != SecretOurs:
		return ActReissue, true
	case s.HasInviteHook:
		return ActInvite, true
	case !s.NotSentRecorded:
		return ActInvitationNotSent, true
	}
	return "", false
}
