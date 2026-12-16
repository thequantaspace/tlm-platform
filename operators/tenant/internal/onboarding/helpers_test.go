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
	"fmt"
	"strings"
	"sync/atomic"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	eventsv1 "k8s.io/api/events/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/metrics"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	timeout  = 20 * time.Second
	interval = 50 * time.Millisecond

	labelCase = "onboarding.example.test/case"
	setupPath = "/start"
	hookPort  = 8443
)

// The admin's values are distinctive, so the log check can't miss them in other text.
var testAdmin = tlmv1alpha1.TenantAdmin{FirstName: "Zelda", LastName: "Quixote", Email: "zq-admin@example.com"}

// otherEmail is a changed spec.admin email; the log check looks for it too.
const otherEmail = "someone-else@example.com"

var caseCounter atomic.Int32

// tc is one test's Tenant, namespace and blueprints. widget serves provisionAdmin and adminStatus,
// gadget serves inviteAdmin. Each blueprint applies only to this Tenant, through its label.
type tc struct {
	name, ns       string
	widget, gadget string
	app            *fakeApp
	withoutInvite  bool
	withoutStatus  bool
	conflictingBP  bool
	// withoutOnboarding: no blueprint declares any onboarding hook, as for an app with no admin.
	withoutOnboarding bool
}

type caseOpt func(*tc)

var (
	noInviteHook = func(c *tc) { c.withoutInvite = true }
	noStatusHook = func(c *tc) { c.withoutStatus = true }
	hookConflict = func(c *tc) { c.conflictingBP = true }
	noOnboarding = func(c *tc) { c.withoutOnboarding = true }
)

func newCase(opts ...caseOpt) *tc {
	GinkgoHelper()
	n := caseCounter.Add(1)
	c := &tc{name: fmt.Sprintf("ob%d", n), widget: fmt.Sprintf("widget-c%d", n), gadget: fmt.Sprintf("gadget-c%d", n), app: newApp()}
	c.ns = tenantNamespace(c.name)
	for _, o := range opts {
		o(c)
	}
	ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: c.ns}}
	Expect(k8sClient.Create(ctx, ns)).To(Succeed())

	widget := &tlmv1alpha1.Onboarding{ProvisionAdmin: &tlmv1alpha1.ProvisionAdminHook{
		Hook: tlmv1alpha1.Hook{Path: pathProvision, ServicePort: hookPort}, SetupPath: setupPath,
		Fields: map[string]string{fieldTier: tierGold},
	}}
	if !c.withoutStatus {
		widget.AdminStatus = &tlmv1alpha1.Hook{Path: "/hook/status", ServicePort: hookPort}
	}
	if c.withoutOnboarding {
		widget = nil
		c.withoutInvite = true
	}
	c.createBlueprint(c.widget, widget)
	if !c.withoutInvite {
		c.createBlueprint(c.gadget, &tlmv1alpha1.Onboarding{InviteAdmin: &tlmv1alpha1.Hook{Path: "/hook/invite", ServicePort: hookPort}})
	}
	if c.conflictingBP {
		c.createBlueprint(fmt.Sprintf("gizmo-c%d", n), &tlmv1alpha1.Onboarding{InviteAdmin: &tlmv1alpha1.Hook{Path: "/hook/invite", ServicePort: hookPort}})
	}

	t := &tlmv1alpha1.Tenant{
		ObjectMeta: metav1.ObjectMeta{Name: c.name, Labels: map[string]string{labelCase: c.name}},
		Spec:       tlmv1alpha1.TenantSpec{DisplayName: c.name, Subdomain: c.name, Plan: tlmv1alpha1.PlanFree, Admin: testAdmin},
	}
	Expect(k8sClient.Create(ctx, t)).To(Succeed())
	DeferCleanup(func() {
		Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, t))).To(Succeed())
		Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Namespace: c.ns, Name: InviteSecretName}}))).To(Succeed())
	})
	return c
}

func (c *tc) createBlueprint(name string, o *tlmv1alpha1.Onboarding) {
	GinkgoHelper()
	bp := &tlmv1alpha1.ServiceBlueprint{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec: tlmv1alpha1.ServiceBlueprintSpec{
			Target:            tlmv1alpha1.BlueprintTarget{APIVersion: "example.test/v1", Kind: "Widget"},
			Eligibility:       tlmv1alpha1.Eligibility{Plans: []tlmv1alpha1.Plan{tlmv1alpha1.PlanFree, tlmv1alpha1.PlanSubscription}, TenantSelector: &metav1.LabelSelector{MatchLabels: map[string]string{labelCase: c.name}}},
			DefaultEnablement: tlmv1alpha1.DefaultEnablementOptOut,
			Readiness:         tlmv1alpha1.Readiness{Condition: "Deployed"},
			Ingress:           []tlmv1alpha1.IngressPath{{Path: setupPath, PathType: tlmv1alpha1.IngressPathTypeExact, ServicePort: hookPort}},
			Onboarding:        o,
		},
	}
	Expect(k8sClient.Create(ctx, bp)).To(Succeed())
	DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, bp))).To(Succeed()) })
}

func (c *tc) tenant() *tlmv1alpha1.Tenant {
	GinkgoHelper()
	t := &tlmv1alpha1.Tenant{}
	Expect(k8sClient.Get(ctx, types.NamespacedName{Name: c.name}, t)).To(Succeed())
	return t
}

func (c *tc) key() string { return ProvisionKey(c.tenant().UID) }

// setReady writes TenantReady=True and phase Ready, as the main reconciler would.
func (c *tc) setReady() {
	GinkgoHelper()
	Eventually(func() error {
		t := c.tenant()
		meta.SetStatusCondition(&t.Status.Conditions, metav1.Condition{
			Type: tlmv1alpha1.TenantConditionTenantReady, Status: metav1.ConditionTrue, Reason: "Test", Message: "set by the test",
			ObservedGeneration: t.Generation,
		})
		t.Status.Phase = tlmv1alpha1.TenantPhaseReady
		t.Status.ObservedGeneration = t.Generation
		return k8sClient.Status().Update(ctx, t)
	}, timeout, interval).Should(Succeed())
}

func (c *tc) cond() *metav1.Condition {
	t := &tlmv1alpha1.Tenant{}
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: c.name}, t); err != nil {
		return nil
	}
	return meta.FindStatusCondition(t.Status.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)
}

// expectReason waits until AdminProvisioned has status and reason, and returns the condition.
func (c *tc) expectReason(status metav1.ConditionStatus, reason string) *metav1.Condition {
	GinkgoHelper()
	var got *metav1.Condition
	Eventually(func() string {
		got = c.cond()
		if got == nil {
			return "<missing>"
		}
		return string(got.Status) + "/" + got.Reason + ": " + got.Message
	}, timeout, interval).Should(HavePrefix(string(status) + "/" + reason + ":"))
	return got
}

// expectProvisioned waits for adminProvisioned and the other two onboarding flags.
func (c *tc) expectProvisioned(sent, activated bool) {
	GinkgoHelper()
	Eventually(func() [3]bool {
		st := c.tenant().Status
		return [3]bool{st.AdminProvisioned, st.InvitationSent, st.AdminActivated}
	}, timeout, interval).Should(Equal([3]bool{true, sent, activated}))
}

const opStatus = "status"

func (c *tc) secret() (*corev1.Secret, bool) {
	s := &corev1.Secret{}
	err := k8sClient.Get(ctx, types.NamespacedName{Namespace: c.ns, Name: InviteSecretName}, s)
	if apierrors.IsNotFound(err) {
		return nil, false
	}
	Expect(err).NotTo(HaveOccurred())
	return s, true
}

func (c *tc) expectNoSecret() {
	GinkgoHelper()
	Eventually(func() bool { _, ok := c.secret(); return ok }, timeout, interval).Should(BeFalse())
}

// settled waits until the Tenant's resourceVersion holds still for a second.
func (c *tc) settled() string {
	GinkgoHelper()
	var last string
	Eventually(func() bool {
		rv := c.tenant().ResourceVersion
		stable := rv == last
		last = rv
		return stable
	}, timeout, time.Second).Should(BeTrue())
	return last
}

// events lists the reasons and notes of the events about this Tenant.
func (c *tc) events(reason string) []string {
	list := &eventsv1.EventList{}
	Expect(k8sClient.List(ctx, list)).To(Succeed())
	var out []string
	for _, e := range list.Items {
		if e.Regarding.Name == c.name && e.Regarding.Kind == "Tenant" && e.Reason == reason {
			out = append(out, e.Note)
		}
	}
	return out
}

func (c *tc) annotate(key, value string) {
	GinkgoHelper()
	Eventually(func() error {
		t := c.tenant()
		if t.Annotations == nil {
			t.Annotations = map[string]string{}
		}
		t.Annotations[key] = value
		return k8sClient.Update(ctx, t)
	}, timeout, interval).Should(Succeed())
}

func (c *tc) update(mut func(*tlmv1alpha1.Tenant)) {
	GinkgoHelper()
	Eventually(func() error {
		t := c.tenant()
		mut(t)
		return k8sClient.Update(ctx, t)
	}, timeout, interval).Should(Succeed())
}

// onboardingOwner returns the field manager that owns the AdminProvisioned condition's status.
func (c *tc) onboardingOwner() []string {
	var owners []string
	for _, mf := range c.tenant().ManagedFields {
		if mf.Subresource == opStatus && mf.FieldsV1 != nil &&
			strings.Contains(mf.FieldsV1.GetRawString(), `k:{\"type\":\"AdminProvisioned\"}`) {
			owners = append(owners, mf.Manager)
		}
	}
	return owners
}

// statusOwners returns the field managers that own status.<field>.
func (c *tc) statusOwners(field string) []string {
	var owners []string
	for _, mf := range c.tenant().ManagedFields {
		if mf.Subresource == opStatus && mf.FieldsV1 != nil && strings.Contains(mf.FieldsV1.GetRawString(), `"f:`+field+`"`) {
			owners = append(owners, mf.Manager)
		}
	}
	return owners
}

// pollLogs returns the pollAfter values the operator logged for this Tenant.
func (c *tc) pollLogs() []string {
	var out []string
	for line := range strings.SplitSeq(logs.String(), "\n") {
		if !strings.Contains(line, "the admin hasn't completed setup yet") || !strings.Contains(line, `"tenant": "`+c.name+`"`) {
			continue
		}
		if _, v, ok := strings.Cut(line, `"pollAfter": "`); ok {
			v, _, _ = strings.Cut(v, `"`)
			out = append(out, v)
		}
	}
	return out
}

// isStatus reports whether a status write records field set to true.
func setsFlag(obj client.Object, flag string) bool {
	t, ok := obj.(*tlmv1alpha1.Tenant)
	if !ok {
		return false
	}
	switch flag {
	case "adminProvisioned":
		return t.Status.AdminProvisioned
	case "invitationSent":
		return t.Status.InvitationSent
	}
	return false
}

// seriesOf counts the tlm_onboarding_steps_total series labelled tenant=name.
func seriesOf(name string) int {
	GinkgoHelper()
	families, err := metrics.Registry.Gather()
	Expect(err).NotTo(HaveOccurred())
	n := 0
	for _, f := range families {
		if f.GetName() != "tlm_onboarding_steps_total" {
			continue
		}
		for _, m := range f.GetMetric() {
			for _, l := range m.GetLabel() {
				if l.GetName() == "tenant" && l.GetValue() == name {
					n++
				}
			}
		}
	}
	return n
}
