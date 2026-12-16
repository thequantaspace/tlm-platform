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
	"fmt"
	"path/filepath"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/envtest"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

var (
	// latecomerGVK joins a group the API server already serves; stragglerGVK brings a group of its own.
	latecomerGVK = schema.GroupVersionKind{Group: groupExample, Version: "v1", Kind: "Latecomer"}
	stragglerGVK = schema.GroupVersionKind{Group: "late.example.test", Version: "v1", Kind: "Straggler"}
)

// installLateCRD installs one CRD of testdata/late-crds through envtest, after the manager started,
// and waits until the API server serves it. A second install of the same CRD is a no-op.
func installLateCRD(file string) {
	GinkgoHelper()
	_, err := envtest.InstallCRDs(cfg, envtest.CRDInstallOptions{
		Paths:              []string{filepath.Join("testdata", "late-crds", file)},
		ErrorIfPathMissing: true,
	})
	Expect(err).NotTo(HaveOccurred())
}

var _ = Describe("late CRD install (milestone 10)", func() {
	It("creates the child of a blueprint whose target CRD is installed after the manager started, with no restart", func() {
		tenant := unique("t")
		ns := tenantNamespace(tenant)
		late := createBlueprint(unique("late"), target(exampleV1, latecomerGVK.Kind))
		straggler := createBlueprint(unique("straggler"), target(stragglerGVK.GroupVersion().String(), stragglerGVK.Kind))
		createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
		namespaceReady(tenant)

		By("reporting TargetKindNotServed for both kinds, with no watch on either")
		for _, gvk := range []schema.GroupVersionKind{latecomerGVK, stragglerGVK} {
			name := late.Name
			if gvk == stragglerGVK {
				name = straggler.Name
			}
			c := expectCond(tenant, svcCond(name), metav1.ConditionFalse, rollup.ReasonTargetKindNotServed)
			Expect(c.Message).To(Equal(fmt.Sprintf("target %s %s is not served by the API server", gvk.GroupVersion(), gvk.Kind)))
			Expect(reconciler.watches.watching(gvk)).To(BeFalse(), gvk.Kind)
		}
		expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)

		By("installing the Latecomer CRD with no trigger: the child waits for the Tenant's next retry")
		// Every pass fails on a kind that isn't served, so the Tenant sits in the workqueue's
		// exponential backoff (5ms doubling, capped at 1000s); the 5 minute resync only follows a
		// pass that succeeds. We hold a few seconds of failures first, as a quiet cluster would.
		const hold = 5 * time.Second
		time.Sleep(hold)
		installLateCRD("latecomers.example.test.yaml")
		installed := time.Now()
		Eventually(func() bool { return childGone(latecomerGVK, ns, late.Name) }, 4*hold, 10*time.Millisecond).
			Should(BeFalse(), "the backoff retry creates the child with no trigger")
		noTrigger := time.Since(installed)
		By(fmt.Sprintf("measured: the Latecomer child came %s after its CRD, with no event, after %s of failing passes",
			noTrigger.Round(time.Millisecond), hold))
		Expect(reconciler.watches.watching(latecomerGVK)).To(BeTrue())

		By("driving the backoff to its cap with failing passes, then installing the Straggler CRD: nothing happens")
		// Each event runs a pass at once; each failed pass doubles the next delay. 20 failures put it
		// at the 1000s cap (5ms * 2^20 > 1000s).
		for i := range 20 {
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{"attempt": fmt.Sprint(i)} })
			time.Sleep(100 * time.Millisecond)
		}
		installLateCRD("stragglers.late.example.test.yaml")
		Consistently(func() bool { return childGone(stragglerGVK, ns, straggler.Name) }, 3*time.Second, interval).
			Should(BeTrue(), "the CRD install alone triggers no pass")
		Expect(condOf(tenant, svcCond(straggler.Name)).Reason).To(Equal(rollup.ReasonTargetKindNotServed))

		By("triggering one pass with a blueprint label change")
		triggered := time.Now()
		updateBlueprint(straggler.Name, func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Labels = map[string]string{"example.test/nudge": "1"}
		})
		child := waitChild(stragglerGVK, ns, straggler.Name)
		By(fmt.Sprintf("measured: the Straggler child came %s after the blueprint label change",
			time.Since(triggered).Round(time.Millisecond)))
		expectControlledBy(child, getTenant(tenant))
		Expect(reconciler.watches.watching(stragglerGVK)).To(BeTrue())
		c := expectCond(tenant, svcCond(straggler.Name), metav1.ConditionFalse, readiness.ReasonConditionNotTrue)
		Expect(c.Message).NotTo(ContainSubstring("not served"))
		Eventually(func() string { return getEN(tenant).Annotations[annotationChildKinds] }, timeout, interval).
			Should(And(ContainSubstring("example.test/v1/Latecomer"), ContainSubstring("late.example.test/v1/Straggler")))

		By("following both children's status through the watches it started, to Ready")
		namespaceReady(tenant)
		makeReady(latecomerGVK, ns, late.Name)
		makeReady(stragglerGVK, ns, straggler.Name)
		expectCond(tenant, svcCond(late.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
		expectCond(tenant, svcCond(straggler.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
		expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
	})
})
