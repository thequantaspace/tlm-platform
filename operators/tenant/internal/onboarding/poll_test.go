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
// so a resend long after the first invite polls at the minimum again.
func TestPollIntervalRestartsAtEachInvitation(t *testing.T) {
	now := time.Date(2026, 12, 14, 11, 0, 0, 0, time.UTC)
	tenant := &tlmv1alpha1.Tenant{ObjectMeta: metav1.ObjectMeta{UID: "u1"}}
	meta.SetStatusCondition(&tenant.Status.Conditions, metav1.Condition{
		Type: tlmv1alpha1.TenantConditionAdminProvisioned, Status: metav1.ConditionTrue, Reason: ReasonInvitationSent,
		LastTransitionTime: metav1.NewTime(now.Add(-20 * time.Minute)),
	})
	r := &Reconciler{Now: func() time.Time { return now }}
	p := &pass{r: r, t: tenant}

	if got, want := p.pollInterval(), 2*time.Minute; got != want {
		t.Fatalf("20 minutes after the condition changed: interval %s, want %s", got, want)
	}
	r.invitedAt.Store(tenant.UID, now.Add(-10*time.Second))
	if got, want := p.pollInterval(), DefaultPollMin; got != want {
		t.Fatalf("10 seconds after a resend: interval %s, want %s", got, want)
	}
	r.invitedAt.Store(tenant.UID, now.Add(-time.Hour))
	if got, want := p.pollInterval(), 2*time.Minute; got != want {
		t.Fatalf("a send older than the condition change: interval %s, want %s", got, want)
	}
}
