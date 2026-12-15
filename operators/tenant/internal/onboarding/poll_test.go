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
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// A15: the poll interval is clamp(age/10, 30s, 10m), age being the time since the last invitation,
// so a resend long after the first invite polls at the minimum again. The age comes from persisted
// status only, so a fresh process computes the same interval.
func TestPollIntervalRestartsAtEachInvitation(t *testing.T) {
	now := time.Date(2026, 12, 14, 11, 0, 0, 0, time.UTC)
	tenant := &tlmv1alpha1.Tenant{ObjectMeta: metav1.ObjectMeta{UID: "u1"}}
	meta.SetStatusCondition(&tenant.Status.Conditions, metav1.Condition{
		Type: tlmv1alpha1.TenantConditionAdminProvisioned, Status: metav1.ConditionTrue, Reason: ReasonInvitationSent,
		LastTransitionTime: metav1.NewTime(now.Add(-20 * time.Minute)),
	})
	p := &pass{r: &Reconciler{Now: func() time.Time { return now }}, t: tenant}
	sentAt := func(d time.Duration) *metav1.Time { at := metav1.NewTime(now.Add(d)); return &at }

	for _, tc := range []struct {
		name   string
		sentAt *metav1.Time
		want   time.Duration
	}{
		{"no invitationSentAt (a Tenant from before the field): the condition's age", nil, 2 * time.Minute},
		{"10 seconds after a resend", sentAt(-10 * time.Second), DefaultPollMin},
		{"5 minutes after a resend", sentAt(-5 * time.Minute), DefaultPollMin},
		{"15 minutes after a resend", sentAt(-15 * time.Minute), 90 * time.Second},
		{"a send older than the condition's last transition", sentAt(-time.Hour), 2 * time.Minute},
	} {
		tenant.Status.InvitationSentAt = tc.sentAt
		if got := p.pollInterval(); got != tc.want {
			t.Errorf("%s: interval %s, want %s", tc.name, got, tc.want)
		}
	}

	tenant.Status.Conditions = nil
	tenant.Status.InvitationSentAt = sentAt(-3 * time.Hour)
	if got := p.pollInterval(); got != DefaultPollMax {
		t.Errorf("3 hours after the last send: interval %s, want %s", got, DefaultPollMax)
	}
}
