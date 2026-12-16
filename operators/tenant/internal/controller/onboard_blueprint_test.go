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
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// keyType is the key of an HTTPRoute path match's type.
const keyType = "type"

// routeNames lists the HTTPRoutes in ns.
func routeNames(ns string) []string {
	GinkgoHelper()
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(ingress.HTTPRouteGVK.GroupVersion().WithKind(ingress.HTTPRouteGVK.Kind + "List"))
	Expect(k8sClient.List(ctx, list, client.InNamespace(ns))).To(Succeed())
	names := make([]string, 0, len(list.Items))
	for _, u := range list.Items {
		names = append(names, u.GetName())
	}
	return names
}

// The envtest twin of the demo's "register search" step.
var _ = Describe("onboarding a blueprint onto a Ready tenant (milestone 10)", func() {
	It("onboards a routed blueprint with a dependency onto a Ready tenant and changes nothing else", func() {
		tenant := unique("t")
		ns := tenantNamespace(tenant)
		base := createBlueprint(unique("base"))
		alpha := createBlueprint(unique(bpAlpha), dependsOn(base.Name), routes(exactPath("/alpha")))
		createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
		namespaceReady(tenant)
		makeReady(widgetGVK, ns, base.Name)
		makeReady(widgetGVK, ns, alpha.Name)
		acceptIngress(ns, alpha.Name)
		expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)

		// What must not change: alpha's child, route and policy, and base's child.
		untouched := map[string]schema.GroupVersionKind{
			"alpha child":  widgetGVK,
			"alpha route":  ingress.HTTPRouteGVK,
			"alpha policy": ingress.BackendTLSPolicyGVK,
			"base child":   widgetGVK,
		}
		nameOf := map[string]string{"alpha child": alpha.Name, "alpha route": alpha.Name, "alpha policy": alpha.Name, "base child": base.Name}
		versions := func() map[string]string {
			out := map[string]string{}
			for what, gvk := range untouched {
				u, err := childOf(gvk, ns, nameOf[what])
				Expect(err).NotTo(HaveOccurred(), what)
				out[what] = u.GetResourceVersion()
			}
			return out
		}
		before := versions()
		Expect(routeNames(ns)).To(ConsistOf(alpha.Name))
		phases := recordPhases(tenant)

		By("registering searchlike, which depends on base and routes an Exact path")
		search := createBlueprint(unique("searchlike"), dependsOn(base.Name), routes(exactPath("/searchlike")))
		Eventually(func() []string { return getEN(tenant).Spec.Services }, timeout, interval).
			Should(ConsistOf(base.Name, alpha.Name, search.Name))
		expectPhase(tenant, tlmv1alpha1.TenantPhaseProvisioning)
		c := expectCond(tenant, svcCond(search.Name), metav1.ConditionFalse, rollup.ReasonDependenciesNotReady)
		Expect(c.Message).To(Equal("waiting for NamespaceReady"))
		Expect(childGone(widgetGVK, ns, search.Name)).To(BeTrue())

		By("creating its child only after base's ServiceReady, and exactly one new HTTPRoute")
		namespaceReady(tenant)
		child := waitChild(widgetGVK, ns, search.Name)
		baseReady := condOf(tenant, svcCond(base.Name))
		Expect(baseReady.Status).To(Equal(metav1.ConditionTrue))
		Expect(child.GetCreationTimestamp().Time).NotTo(BeTemporally("<", baseReady.LastTransitionTime.Time))
		getRoute(ns, search.Name)
		Expect(routeNames(ns)).To(ConsistOf(alpha.Name, search.Name))
		Expect(routeRules(ns, search.Name)).To(ConsistOf(HaveKeyWithValue("matches", ConsistOf(
			HaveKeyWithValue("path", map[string]any{keyType: string(tlmv1alpha1.IngressPathTypeExact), "value": "/searchlike"})))))

		By("going back to Ready, through Provisioning and never Degraded, with nothing else changed")
		makeReady(widgetGVK, ns, search.Name)
		acceptIngress(ns, search.Name)
		expectCond(tenant, svcCond(search.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
		expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
		Expect(versions()).To(Equal(before))
		seen := phases()
		Expect(seen).To(ContainElement(tlmv1alpha1.TenantPhaseProvisioning))
		Expect(seen).NotTo(ContainElement(tlmv1alpha1.TenantPhaseDegraded), "phases seen: %v", seen)
		Expect(seen[len(seen)-1]).To(Equal(tlmv1alpha1.TenantPhaseReady))

		By("deleting searchlike prunes its child, route and policy, and leaves the rest unchanged")
		Expect(k8sClient.Delete(ctx, search)).To(Succeed())
		servicesChanged(tenant, base.Name, alpha.Name)
		expectNoChild(widgetGVK, ns, search.Name)
		expectNoChild(ingress.HTTPRouteGVK, ns, search.Name)
		expectNoChild(ingress.BackendTLSPolicyGVK, ns, search.Name)
		Eventually(func() *metav1.Condition { return condOf(tenant, svcCond(search.Name)) }, timeout, interval).Should(BeNil())
		expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
		Expect(routeNames(ns)).To(ConsistOf(alpha.Name))
		Expect(versions()).To(Equal(before))
		seen = phases()
		Expect(seen).NotTo(ContainElement(tlmv1alpha1.TenantPhaseDegraded), "phases seen: %v", seen)
	})
})
