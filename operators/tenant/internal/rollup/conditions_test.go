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

package rollup

import (
	"testing"
	"time"

	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
)

const (
	alpha   = "alpha"
	beta    = "beta"
	tenantA = "acme"
	siteURL = "https://acme.example.test"
)

// alphaServiceReady is the condition type of a service named alpha.
const alphaServiceReady = "AlphaServiceReady"

func ens(generation int64, ready *metav1.Condition) *tlmv1alpha1.ExtendedNamespace {
	e := &tlmv1alpha1.ExtendedNamespace{}
	e.Generation = generation
	if ready != nil {
		e.Status.Conditions = []metav1.Condition{*ready}
	}
	return e
}

func ensReady(status metav1.ConditionStatus, reason string, observed int64) *metav1.Condition {
	return &metav1.Condition{Type: tlmv1alpha1.ExtendedNamespaceConditionReady, Status: status, Reason: reason, Message: "detail", ObservedGeneration: observed}
}

func TestNamespaceCondition(t *testing.T) {
	tests := []struct {
		name       string
		en         *tlmv1alpha1.ExtendedNamespace
		wantStatus metav1.ConditionStatus
		wantReason string
		wantMsg    string
	}{
		{"nil ExtendedNamespace", nil, metav1.ConditionFalse, ReasonNamespaceProvisioning,
			"waiting for ExtendedNamespace acme: Ready condition missing"},
		{"missing Ready", ens(1, nil), metav1.ConditionFalse, ReasonNamespaceProvisioning,
			"waiting for ExtendedNamespace acme: Ready condition missing"},
		{"stale Ready", ens(3, ensReady(metav1.ConditionTrue, "Ready", 2)), metav1.ConditionFalse, ReasonNamespaceProvisioning,
			"waiting for ExtendedNamespace acme: Ready condition is for generation 2, not 3"},
		{"True", ens(2, ensReady(metav1.ConditionTrue, "Ready", 2)), metav1.ConditionTrue, ReasonNamespaceReady,
			"namespace tenant-acme and its prerequisites are ready"},
		{"NamespaceNotReady", ens(1, ensReady(metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonNamespaceNotReady, 1)),
			metav1.ConditionFalse, ReasonNamespaceProvisioning, "waiting for ExtendedNamespace acme: NamespaceNotReady: detail"},
		{"CertificatesNotReady", ens(1, ensReady(metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady, 1)),
			metav1.ConditionFalse, ReasonNamespaceProvisioning, "waiting for ExtendedNamespace acme: CertificatesNotReady: detail"},
		{"NamespaceConflict", ens(1, ensReady(metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonNamespaceConflict, 1)),
			metav1.ConditionFalse, ReasonNamespaceFailed, "ExtendedNamespace acme: NamespaceConflict: detail"},
		{"ApplyFailed", ens(1, ensReady(metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonApplyFailed, 1)),
			metav1.ConditionFalse, ReasonNamespaceFailed, "ExtendedNamespace acme: ApplyFailed: detail"},
		{"Terminating", ens(2, ensReady(metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonTerminating, 2)),
			metav1.ConditionFalse, ReasonDeleting, "ExtendedNamespace acme: detail"},
		{"APIServerEndpointsUnavailable", ens(1, ensReady(metav1.ConditionFalse, "APIServerEndpointsUnavailable", 1)),
			metav1.ConditionFalse, ReasonNamespaceFailed, "ExtendedNamespace acme: APIServerEndpointsUnavailable: detail"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got := NamespaceCondition(tenantA, tt.en, 7)
			g.Expect(got.Type).To(Equal(tlmv1alpha1.TenantConditionNamespaceReady))
			g.Expect(got.Status).To(Equal(tt.wantStatus))
			g.Expect(got.Reason).To(Equal(tt.wantReason))
			g.Expect(got.Message).To(Equal(tt.wantMsg))
			g.Expect(got.ObservedGeneration).To(Equal(int64(7)))
		})
	}
}

func nsCond(ready bool) metav1.Condition {
	if ready {
		return Condition(tlmv1alpha1.TenantConditionNamespaceReady, true, ReasonNamespaceReady, "ok", 1)
	}
	return Condition(tlmv1alpha1.TenantConditionNamespaceReady, false, ReasonNamespaceProvisioning, "wait", 1)
}

func ingCond(ready bool) metav1.Condition {
	if ready {
		return Condition(tlmv1alpha1.TenantConditionIngressReady, true, ingress.ReasonRouteAccepted, "ok", 1)
	}
	return Condition(tlmv1alpha1.TenantConditionIngressReady, false, ingress.ReasonRoutePending, "wait", 1)
}

func svc(bp string, ready bool, reason string) ServiceOutcome {
	return ServiceOutcome{Blueprint: bp, Result: readiness.Result{Ready: ready, Reason: reason, Message: bp + " msg", ReadyReplicas: 1, DesiredReplicas: 2}}
}

func TestTenantReady(t *testing.T) {
	zeta, mu := svc("zeta", false, readiness.ReasonWorkloadsNotReady), svc("mu", false, readiness.ReasonWorkloadsNotReady)
	okSvc := svc(alpha, true, readiness.ReasonServiceReady)
	tests := []struct {
		name       string
		in         Inputs
		wantStatus metav1.ConditionStatus
		wantReason string
		wantMsg    string
	}{
		{"all ready", Inputs{Namespace: nsCond(true), Services: []ServiceOutcome{okSvc}, Ingress: ingCond(true)},
			metav1.ConditionTrue, ReasonTenantReady, "namespace, 1 services and ingress are ready"},
		{"namespace wins", Inputs{Namespace: nsCond(false), Services: []ServiceOutcome{zeta}, Ingress: ingCond(false)},
			metav1.ConditionFalse, ReasonNamespaceNotReady, "not ready: IngressReady, NamespaceReady, ZetaServiceReady"},
		{"services before ingress", Inputs{Namespace: nsCond(true), Services: []ServiceOutcome{zeta, okSvc, mu}, Ingress: ingCond(false)},
			metav1.ConditionFalse, ReasonServicesNotReady, "not ready: IngressReady, MuServiceReady, ZetaServiceReady"},
		{"ingress only", Inputs{Namespace: nsCond(true), Services: []ServiceOutcome{okSvc}, Ingress: ingCond(false)},
			metav1.ConditionFalse, ReasonIngressNotReady, "not ready: IngressReady"},
		{"no services", Inputs{Namespace: nsCond(true), Ingress: ingCond(true)},
			metav1.ConditionTrue, ReasonTenantReady, "namespace, 0 services and ingress are ready"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			tt.in.Generation = 4
			got := TenantReady(tt.in)
			g.Expect(got.Type).To(Equal(tlmv1alpha1.TenantConditionTenantReady))
			g.Expect(got.Status).To(Equal(tt.wantStatus))
			g.Expect(got.Reason).To(Equal(tt.wantReason))
			g.Expect(got.Message).To(Equal(tt.wantMsg))
			g.Expect(got.ObservedGeneration).To(Equal(int64(4)))
		})
	}
}

func TestServices(t *testing.T) {
	g := NewWithT(t)
	got := Services(Inputs{Services: []ServiceOutcome{
		{Blueprint: "zeta", Result: readiness.Result{ReadyReplicas: 1, DesiredReplicas: 3}},
		{Blueprint: alpha, Result: readiness.Result{ReadyReplicas: 2, DesiredReplicas: 2}},
		{Blueprint: "mu"},
	}})
	g.Expect(got).To(Equal([]tlmv1alpha1.ServiceStatus{
		{Name: alpha, ReadyReplicas: 2, DesiredReplicas: 2},
		{Name: "mu"},
		{Name: "zeta", ReadyReplicas: 1, DesiredReplicas: 3},
	}))
	g.Expect(Services(Inputs{})).To(BeEmpty())
}

func TestServiceCondition(t *testing.T) {
	g := NewWithT(t)
	got := ServiceCondition(ServiceOutcome{Blueprint: "voice-chat", Result: readiness.Result{Ready: true, Reason: "R", Message: "M"}}, 9)
	g.Expect(got).To(Equal(metav1.Condition{Type: "VoiceChatServiceReady", Status: metav1.ConditionTrue, Reason: "R", Message: "M", ObservedGeneration: 9}))
	got = ServiceCondition(ServiceOutcome{Blueprint: "widget.store", Result: readiness.Result{Reason: "W"}}, 1)
	g.Expect(got.Type).To(Equal("WidgetStoreServiceReady"))
	g.Expect(got.Status).To(Equal(metav1.ConditionFalse))
}

func TestIsFailure(t *testing.T) {
	failures := []string{
		ReasonNamespaceFailed, ReasonNamespaceConflict, ReasonApplyFailed, ReasonBlueprintInvalid, ReasonDependencyCycle,
		ReasonDependencyNotApplicable, ReasonValueMappingFailed, ReasonTargetKindNotServed, ReasonChildConflict, ReasonSecretConflict,
		readiness.ReasonIrreconcilable, readiness.ReasonManifestUnreadable, ingress.ReasonPathConflict,
		ingress.ReasonRouteNotAccepted, ingress.ReasonBackendTLSPolicyNotAccepted,
	}
	waits := []string{
		"", ReasonNamespaceReady, ReasonNamespaceProvisioning, ReasonDependenciesNotReady, ReasonTenantReady,
		ReasonNamespaceNotReady, ReasonServicesNotReady, ReasonIngressNotReady,
		readiness.ReasonServiceReady, readiness.ReasonConditionNotTrue, readiness.ReasonWorkloadsNotReady,
		ingress.ReasonNoIngressPaths, ingress.ReasonRouteAccepted, ingress.ReasonRoutePending, ingress.ReasonBackendTLSPolicyPending,
		ReasonDeleting, ReasonDeletionBlocked,
	}
	for _, r := range failures {
		t.Run("failure "+r, func(t *testing.T) { NewWithT(t).Expect(IsFailure(r)).To(BeTrue()) })
	}
	for _, r := range waits {
		t.Run("wait "+r, func(t *testing.T) { NewWithT(t).Expect(IsFailure(r)).To(BeFalse()) })
	}
}

func TestApply(t *testing.T) {
	old := metav1.NewTime(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC))
	prior := func() tlmv1alpha1.TenantStatus {
		return tlmv1alpha1.TenantStatus{
			Phase:               tlmv1alpha1.TenantPhaseProvisioning,
			URL:                 "https://old.example.test",
			Services:            []tlmv1alpha1.ServiceStatus{{Name: "gone"}},
			AdminProvisioned:    true,
			InvitationSent:      true,
			InvitationSentAt:    &old,
			AdminActivated:      false,
			InviteResendHandled: "r1",
			ObservedGeneration:  1,
			Conditions: []metav1.Condition{
				{Type: tlmv1alpha1.TenantConditionAdminProvisioned, Status: metav1.ConditionTrue, Reason: "Done", LastTransitionTime: old},
				{Type: "GoneServiceReady", Status: metav1.ConditionFalse, Reason: "X", LastTransitionTime: old},
				{Type: alphaServiceReady, Status: metav1.ConditionTrue, Reason: "Old", LastTransitionTime: old, ObservedGeneration: 1},
				{Type: "CustomThing", Status: metav1.ConditionTrue, Reason: "Keep", LastTransitionTime: old},
				{Type: tlmv1alpha1.TenantConditionNamespaceReady, Status: metav1.ConditionTrue, Reason: ReasonNamespaceReady, LastTransitionTime: old},
			},
		}
	}

	t.Run("writes conditions, services, url, generation and phase", func(t *testing.T) {
		g := NewWithT(t)
		st := prior()
		in := Inputs{
			Generation: 2,
			Namespace:  Condition(tlmv1alpha1.TenantConditionNamespaceReady, true, ReasonNamespaceReady, "ok", 2),
			Services:   []ServiceOutcome{svc(alpha, true, readiness.ReasonServiceReady), svc(beta, false, readiness.ReasonWorkloadsNotReady)},
			Ingress:    Condition(tlmv1alpha1.TenantConditionIngressReady, true, ingress.ReasonRouteAccepted, "ok", 2),
		}
		Apply(&st, in, siteURL)

		g.Expect(meta.FindStatusCondition(st.Conditions, "GoneServiceReady")).To(BeNil())
		admin := meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)
		g.Expect(admin).NotTo(BeNil())
		g.Expect(admin.Reason).To(Equal("Done"))
		g.Expect(admin.LastTransitionTime).To(Equal(old))
		custom := meta.FindStatusCondition(st.Conditions, "CustomThing")
		g.Expect(custom).NotTo(BeNil())
		g.Expect(custom.Reason).To(Equal("Keep"))

		alphaCond := meta.FindStatusCondition(st.Conditions, alphaServiceReady)
		g.Expect(alphaCond.Reason).To(Equal(readiness.ReasonServiceReady))
		g.Expect(alphaCond.ObservedGeneration).To(Equal(int64(2)))
		g.Expect(alphaCond.LastTransitionTime).To(Equal(old), "status unchanged keeps lastTransitionTime")
		g.Expect(meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionNamespaceReady).LastTransitionTime).To(Equal(old))

		betaCond := meta.FindStatusCondition(st.Conditions, "BetaServiceReady")
		g.Expect(betaCond.Status).To(Equal(metav1.ConditionFalse))
		g.Expect(betaCond.LastTransitionTime.IsZero()).To(BeFalse())

		g.Expect(meta.IsStatusConditionTrue(st.Conditions, tlmv1alpha1.TenantConditionIngressReady)).To(BeTrue())
		tr := meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionTenantReady)
		g.Expect(tr.Reason).To(Equal(ReasonServicesNotReady))
		g.Expect(tr.Message).To(Equal("not ready: BetaServiceReady"))

		g.Expect(st.Services).To(Equal([]tlmv1alpha1.ServiceStatus{
			{Name: alpha, ReadyReplicas: 1, DesiredReplicas: 2}, {Name: beta, ReadyReplicas: 1, DesiredReplicas: 2},
		}))
		g.Expect(st.URL).To(Equal(siteURL))
		g.Expect(st.ObservedGeneration).To(Equal(int64(2)))
		g.Expect(st.Phase).To(Equal(tlmv1alpha1.TenantPhaseProvisioning))
		g.Expect(st.AdminProvisioned).To(BeTrue())
		g.Expect(st.InvitationSent).To(BeTrue())
		g.Expect(st.InvitationSentAt).To(Equal(&old))
		g.Expect(st.AdminActivated).To(BeFalse())
		g.Expect(st.InviteResendHandled).To(Equal("r1"))
	})

	t.Run("never sets onboarding fields", func(t *testing.T) {
		g := NewWithT(t)
		st := tlmv1alpha1.TenantStatus{}
		Apply(&st, Inputs{Generation: 1, Namespace: nsCond(true), Ingress: ingCond(true)}, siteURL)
		g.Expect(st.AdminProvisioned).To(BeFalse())
		g.Expect(st.InvitationSent).To(BeFalse())
		g.Expect(st.InvitationSentAt).To(BeNil())
		g.Expect(st.AdminActivated).To(BeFalse())
		g.Expect(st.InviteResendHandled).To(BeEmpty())
		g.Expect(meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)).To(BeNil())
		g.Expect(st.Phase).To(Equal(tlmv1alpha1.TenantPhaseReady))
	})

	t.Run("services nil when empty", func(t *testing.T) {
		g := NewWithT(t)
		st := prior()
		Apply(&st, Inputs{Generation: 2, Namespace: nsCond(true), Ingress: ingCond(true)}, siteURL)
		g.Expect(st.Services).To(BeNil())
		g.Expect(meta.FindStatusCondition(st.Conditions, alphaServiceReady)).To(BeNil())
		g.Expect(meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)).NotTo(BeNil())
	})

	t.Run("Ready tenant losing readiness without a spec change is Degraded", func(t *testing.T) {
		g := NewWithT(t)
		st := tlmv1alpha1.TenantStatus{Phase: tlmv1alpha1.TenantPhaseReady, ObservedGeneration: 3}
		Apply(&st, Inputs{Generation: 3, Namespace: nsCond(true), Ingress: ingCond(false)}, siteURL)
		g.Expect(st.Phase).To(Equal(tlmv1alpha1.TenantPhaseDegraded))

		st = tlmv1alpha1.TenantStatus{Phase: tlmv1alpha1.TenantPhaseReady, ObservedGeneration: 3}
		Apply(&st, Inputs{Generation: 4, Namespace: nsCond(true), Ingress: ingCond(false)}, siteURL)
		g.Expect(st.Phase).To(Equal(tlmv1alpha1.TenantPhaseProvisioning))
	})
}

func TestApplyDeleting(t *testing.T) {
	g := NewWithT(t)
	old := metav1.NewTime(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC))
	svcCond := metav1.Condition{Type: alphaServiceReady, Status: metav1.ConditionTrue, Reason: "ServiceReady", LastTransitionTime: old, ObservedGeneration: 1}
	admin := metav1.Condition{Type: tlmv1alpha1.TenantConditionAdminProvisioned, Status: metav1.ConditionTrue, Reason: "Done", LastTransitionTime: old}
	st := tlmv1alpha1.TenantStatus{
		Phase: tlmv1alpha1.TenantPhaseReady, URL: siteURL, ObservedGeneration: 1, AdminProvisioned: true,
		Services:   []tlmv1alpha1.ServiceStatus{{Name: alpha, ReadyReplicas: 1, DesiredReplicas: 1}},
		Conditions: []metav1.Condition{svcCond, admin, Condition(tlmv1alpha1.TenantConditionTenantReady, true, ReasonTenantReady, "ok", 1)},
	}
	ns := Condition(tlmv1alpha1.TenantConditionNamespaceReady, false, ReasonDeleting, "ExtendedNamespace acme: terminating", 2)

	ApplyDeleting(&st, ns, ReasonDeletionBlocked, "deleting: waiting", 2)

	g.Expect(st.Phase).To(Equal(tlmv1alpha1.TenantPhaseDeleting))
	g.Expect(st.ObservedGeneration).To(Equal(int64(2)))
	tr := meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionTenantReady)
	g.Expect(tr.Status).To(Equal(metav1.ConditionFalse))
	g.Expect(tr.Reason).To(Equal(ReasonDeletionBlocked))
	g.Expect(tr.Message).To(Equal("deleting: waiting"))
	g.Expect(meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionNamespaceReady).Reason).To(Equal(ReasonDeleting))
	g.Expect(*meta.FindStatusCondition(st.Conditions, alphaServiceReady)).To(Equal(svcCond))
	g.Expect(*meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)).To(Equal(admin))
	g.Expect(st.URL).To(Equal(siteURL))
	g.Expect(st.Services).To(HaveLen(1))
	g.Expect(st.AdminProvisioned).To(BeTrue())
}
