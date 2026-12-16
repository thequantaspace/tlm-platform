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

package controller

import (
	"slices"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
)

// These cases build subdomain conflicts the webhook would refuse; this suite runs without it, as a
// cluster does while the webhook is down (ADR 0001 decision 42).
var _ = Describe("subdomain owner rule", func() {
	var subdomain string
	BeforeEach(func() { subdomain = unique("shared") })

	claimant := func(name string) *tlmv1alpha1.Tenant {
		t := newTenant(name, tlmv1alpha1.PlanFree)
		t.Spec.Subdomain = subdomain
		createTenant(t)
		namespaceReady(name)
		return getTenant(name)
	}
	conflictMessage := func(holder string) string {
		return "subdomain " + subdomain + " is held by Tenant " + holder +
			", which was created first; this Tenant gets no HTTPRoute until " + holder + " is deleted"
	}
	expectConflict := func(loser, holder string) {
		GinkgoHelper()
		c := expectCond(loser, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonSubdomainConflict)
		Expect(c.Message).To(Equal(conflictMessage(holder)))
		Expect(condOf(loser, tlmv1alpha1.TenantConditionTenantReady).Status).To(Equal(metav1.ConditionFalse))
		expectPhase(loser, tlmv1alpha1.TenantPhaseDegraded)
		Expect(getTenant(loser).Status.URL).To(BeEmpty())
	}

	It("gives the host to the older Tenant, keeps the other's services, and hands over on delete", func() {
		bp := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
		// The older Tenant has the larger name, so creation time decides, not the name.
		older := claimant(subdomain + "z")
		time.Sleep(1100 * time.Millisecond)
		younger := claimant(subdomain + "a")
		olderNS, youngerNS := tenantNamespace(older.Name), tenantNamespace(younger.Name)

		route := getRoute(olderNS, bp.Name)
		Expect(route.Object["spec"]).To(HaveKeyWithValue("hostnames", []any{subdomain + "." + testRootDomain}))
		expectConflict(younger.Name, older.Name)
		waitChild(widgetGVK, youngerNS, bp.Name)
		Consistently(func() bool { return childGone(ingress.HTTPRouteGVK, youngerNS, bp.Name) }, time.Second, interval).Should(BeTrue())
		Expect(childGone(ingress.BackendTLSPolicyGVK, youngerNS, bp.Name)).To(BeTrue())

		By("re-reconciling both changes neither the holder's route nor the loser's state")
		rv := route.GetResourceVersion()
		for _, name := range []string{older.Name, younger.Name} {
			updateTenant(name, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{keyTier: "again"} })
		}
		Consistently(func() string { return getRoute(olderNS, bp.Name).GetResourceVersion() }, 2*time.Second, interval).Should(Equal(rv))
		expectConflict(younger.Name, older.Name)

		By("deleting the holder gives the host to the next claimant with no edit to it")
		generation := getTenant(younger.Name).Generation
		deleteTenant(older.Name)
		getRoute(youngerNS, bp.Name)
		expectCond(younger.Name, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonRoutePending)
		Eventually(func() string { return getTenant(younger.Name).Status.URL }, timeout, interval).
			Should(Equal("https://" + subdomain + "." + testRootDomain))
		Expect(getTenant(younger.Name).Generation).To(Equal(generation))
	})

	It("orders Tenants created in the same second by name", func() {
		createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
		var first, second *tlmv1alpha1.Tenant
		Eventually(func() bool {
			// Create the larger name first; only a shared second makes the name decide.
			base := unique(subdomain)
			second, first = claimant(base+"b"), claimant(base+"a")
			if first.CreationTimestamp.Equal(&second.CreationTimestamp) {
				return true
			}
			deleteTenant(second.Name)
			deleteTenant(first.Name)
			return false
		}, timeout, interval).Should(BeTrue())
		expectConflict(second.Name, first.Name)
		expectCond(first.Name, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonRoutePending)
	})

	It("prunes the routes a Tenant already had once an older claimant holds the host", func() {
		bp := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
		older := claimant(subdomain + "o")
		time.Sleep(1100 * time.Millisecond)
		younger := claimant(subdomain + "y")
		youngerNS := tenantNamespace(younger.Name)
		expectConflict(younger.Name, older.Name)

		// Stand in for routes the younger Tenant wrote while it didn't yet see the older one.
		for _, gvk := range []schema.GroupVersionKind{ingress.HTTPRouteGVK, ingress.BackendTLSPolicyGVK} {
			stale := waitChild(gvk, tenantNamespace(older.Name), bp.Name)
			copied := &unstructured.Unstructured{Object: map[string]any{
				"apiVersion": stale.GetAPIVersion(), "kind": stale.GetKind(), "spec": stale.Object["spec"],
			}}
			copied.SetNamespace(youngerNS)
			copied.SetName(bp.Name)
			copied.SetLabels(serviceLabels(younger.Name, bp.Name))
			copied.SetOwnerReferences([]metav1.OwnerReference{ownerRef(younger)})
			Expect(k8sClient.Create(ctx, copied)).To(Succeed())
		}
		updateTenant(younger.Name, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{keyTier: "recheck"} })
		expectNoChild(ingress.HTTPRouteGVK, youngerNS, bp.Name)
		expectNoChild(ingress.BackendTLSPolicyGVK, youngerNS, bp.Name)
		expectConflict(younger.Name, older.Name)
	})

	It("keeps the host with a holder that is being deleted, and gives the third claimant the oldest remaining holder", func() {
		createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
		first := newTenant(subdomain+"a", tlmv1alpha1.PlanFree)
		first.Spec.Subdomain = subdomain
		first.Finalizers = []string{"example.test/hold"}
		createTenant(first)
		namespaceReady(first.Name)
		time.Sleep(1100 * time.Millisecond)
		second := claimant(subdomain + "b")
		time.Sleep(1100 * time.Millisecond)
		third := claimant(subdomain + "c")
		expectConflict(second.Name, first.Name)
		expectConflict(third.Name, first.Name)

		Expect(k8sClient.Delete(ctx, first)).To(Succeed())
		Consistently(func() string { return condOf(second.Name, tlmv1alpha1.TenantConditionIngressReady).Reason }, time.Second, interval).
			Should(Equal(ingress.ReasonSubdomainConflict))

		Eventually(func() error {
			t := getTenant(first.Name)
			t.Finalizers = slices.DeleteFunc(t.Finalizers, func(f string) bool { return f == "example.test/hold" })
			return k8sClient.Update(ctx, t)
		}, timeout, interval).Should(Succeed())
		deleteTenant(first.Name)
		expectCond(second.Name, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonRoutePending)
		expectConflict(third.Name, second.Name)
	})
})
