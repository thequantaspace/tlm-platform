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
	"context"
	"errors"
	"slices"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	"github.com/prometheus/client_golang/prometheus"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// envtest has no garbage collector and no namespace controller, so these specs do their part of
// each handshake by hand: they remove the ExtendedNamespace's foregroundDeletion finalizer, write its
// Terminating status, and finalize the Namespace.

const (
	holdFinalizer = "example.test/hold"
	helmFinalizer = "helm.sdk.operatorframework.io/uninstall-release"
	// contentRemaining is the namespace controller's message while a child's finalizer blocks it.
	contentRemaining = "Some content in the namespace has finalizers remaining: " + helmFinalizer + " in 1 resource instances"
)

// createOwnedNamespace creates tenant-<t> controlled by the Tenant's ExtendedNamespace, as the
// extended namespace operator does.
func createOwnedNamespace(tenant string) {
	GinkgoHelper()
	en := getEN(tenant)
	ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: tenantNamespace(tenant), OwnerReferences: []metav1.OwnerReference{{
		APIVersion: tlmv1alpha1.GroupVersion.String(), Kind: "ExtendedNamespace", Name: en.Name, UID: en.UID,
		Controller: new(true), BlockOwnerDeletion: new(true),
	}}}}
	Expect(k8sClient.Create(ctx, ns)).To(Succeed())
	// Runs before the Tenant's own cleanup, which waits for the namespace to go.
	DeferCleanup(func() { removeNamespace(tenantNamespace(tenant)) })
}

// removeNamespace does the namespace controller's part: it deletes the namespace, clears its spec
// finalizers through the finalize subresource, and waits until it is gone.
func removeNamespace(name string) {
	GinkgoHelper()
	cs, err := kubernetes.NewForConfig(cfg)
	Expect(err).NotTo(HaveOccurred())
	Eventually(func(g Gomega) {
		ns, err := cs.CoreV1().Namespaces().Get(ctx, name, metav1.GetOptions{})
		if apierrors.IsNotFound(err) {
			return
		}
		g.Expect(err).NotTo(HaveOccurred())
		if len(ns.Spec.Finalizers) > 0 && !ns.DeletionTimestamp.IsZero() {
			ns.Spec.Finalizers = nil
			_, err = cs.CoreV1().Namespaces().Finalize(ctx, ns, metav1.UpdateOptions{})
			g.Expect(err).NotTo(HaveOccurred())
		}
		g.Expect(client.IgnoreNotFound(cs.CoreV1().Namespaces().Delete(ctx, name, metav1.DeleteOptions{}))).To(Succeed())
		_, err = cs.CoreV1().Namespaces().Get(ctx, name, metav1.GetOptions{})
		g.Expect(apierrors.IsNotFound(err)).To(BeTrue(), "namespace %s is still there", name)
	}, timeout, interval).Should(Succeed())
}

// setTerminating writes the extended namespace operator's Terminating status on a deleting
// ExtendedNamespace.
func setTerminating(tenant, message string) {
	GinkgoHelper()
	Eventually(func() error {
		en := getEN(tenant)
		meta.SetStatusCondition(&en.Status.Conditions, metav1.Condition{
			Type: tlmv1alpha1.ExtendedNamespaceConditionReady, Status: metav1.ConditionFalse,
			Reason: tlmv1alpha1.ExtendedNamespaceReasonTerminating, Message: message, ObservedGeneration: en.Generation,
		})
		en.Status.ObservedGeneration = en.Generation
		return k8sClient.Status().Update(ctx, en)
	}, timeout, interval).Should(Succeed())
}

func finalizersOf(name string) []string {
	t := &tlmv1alpha1.Tenant{}
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: name}, t); err != nil {
		return []string{"<" + err.Error() + ">"}
	}
	return t.Finalizers
}

func expectFinalizers(name string, want ...string) {
	GinkgoHelper()
	Eventually(func() []string { return finalizersOf(name) }, timeout, interval).Should(Equal(want))
}

// enDeleting waits until the ExtendedNamespace is being deleted in the foreground, and returns it.
func enDeleting(tenant string) *tlmv1alpha1.ExtendedNamespace {
	GinkgoHelper()
	var en *tlmv1alpha1.ExtendedNamespace
	Eventually(func(g Gomega) {
		en = getEN(tenant)
		g.Expect(en.DeletionTimestamp.IsZero()).To(BeFalse())
		g.Expect(en.Finalizers).To(ContainElement(metav1.FinalizerDeleteDependents))
	}, timeout, interval).Should(Succeed())
	return en
}

func enGone(tenant string) bool {
	return apierrors.IsNotFound(k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, &tlmv1alpha1.ExtendedNamespace{}))
}

// expectOneEvent waits until exactly one event of reason exists for the Tenant, and checks that no more come.
func expectOneEvent(tenant, reason string) []string {
	GinkgoHelper()
	Eventually(func() []string { return tenantEvents(tenant, reason) }, timeout, interval).Should(HaveLen(1))
	Consistently(func() []string { return tenantEvents(tenant, reason) }, time.Second, interval).Should(HaveLen(1))
	return tenantEvents(tenant, reason)
}

// readyTenant creates a Tenant with one routed blueprint and a generated Secret, whose namespace the
// ExtendedNamespace controls, and waits until it is TenantReady.
func readyTenant(tenant string) string {
	GinkgoHelper()
	bp := createBlueprint(unique("widget"), onlyFor(tenant), routes(exactPath("/alpha")), generates("signing-key"))
	caseTenant(tenant)
	createOwnedNamespace(tenant)
	namespaceReady(tenant)
	ns := tenantNamespace(tenant)
	makeReady(widgetGVK, ns, bp.Name)
	acceptIngress(ns, bp.Name)
	expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionTrue, rollup.ReasonTenantReady)
	return bp.Name
}

var _ = Describe("Tenant finalizer (milestone 9)", func() {
	var tenant, ns string
	BeforeEach(func() {
		tenant = unique("fin")
		ns = tenantNamespace(tenant)
	})

	Describe("adding it", func() {
		It("stores the finalizer before the ExtendedNamespace exists, across a failed finalizer patch", func() {
			faults.patchTenant.Store(tenant, errors.New("injected patch failure"))
			DeferCleanup(func() { faults.patchTenant.Delete(tenant) })
			caseTenant(tenant)

			Consistently(func(g Gomega) {
				g.Expect(finalizersOf(tenant)).To(BeEmpty())
				g.Expect(enGone(tenant)).To(BeTrue(), "the ExtendedNamespace exists while the Tenant lacks the finalizer")
			}, 2*time.Second, interval).Should(Succeed())

			faults.patchTenant.Delete(tenant)
			expectFinalizers(tenant, tlmv1alpha1.TenantFinalizer)
			getEN(tenant)
		})

		It("gives a Tenant without it the finalizer on the next resync, and writes nothing else", func() {
			bp := readyTenant(tenant)
			Eventually(func() bool { return getTenant(tenant).Status.ObservedGeneration == getTenant(tenant).Generation }, timeout, interval).Should(BeTrue())
			time.Sleep(time.Second)

			By("removing it, as a Tenant from before milestone 9 lacks it")
			t := getTenant(tenant)
			patch := client.MergeFromWithOptions(t.DeepCopy(), client.MergeFromWithOptimisticLock{})
			t.Finalizers = nil
			Expect(k8sClient.Patch(ctx, t, patch)).To(Succeed())
			status := t.Status.DeepCopy()
			enRV := getEN(tenant).ResourceVersion
			child := waitChild(widgetGVK, ns, bp)
			route := getRoute(ns, bp)
			secret := waitSecret(ns, "signing-key")

			Eventually(func() []string { return finalizersOf(tenant) }, testResync+5*time.Second, interval).
				Should(Equal([]string{tlmv1alpha1.TenantFinalizer}))
			Expect(getTenant(tenant).Status).To(Equal(*status))
			Expect(getEN(tenant).ResourceVersion).To(Equal(enRV))
			Expect(waitChild(widgetGVK, ns, bp).GetResourceVersion()).To(Equal(child.GetResourceVersion()))
			Expect(getRoute(ns, bp).GetResourceVersion()).To(Equal(route.GetResourceVersion()))
			Expect(waitSecret(ns, "signing-key").ResourceVersion).To(Equal(secret.ResourceVersion))
		})

		It("keeps another finalizer when it adds and removes its own", func() {
			t := newTenant(tenant, tlmv1alpha1.PlanFree)
			t.Labels = map[string]string{caseLabel: tenant}
			t.Finalizers = []string{holdFinalizer}
			createTenant(t)
			expectFinalizers(tenant, holdFinalizer, tlmv1alpha1.TenantFinalizer)

			Expect(k8sClient.Delete(ctx, getTenant(tenant))).To(Succeed())
			enDeleting(tenant)
			releaseEN(tenant)
			expectFinalizers(tenant, holdFinalizer)

			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Finalizers = nil })
			expectTenantGone(tenant)
		})
	})

	Describe("deletion", func() {
		It("reports Deleting, deletes the ExtendedNamespace in the foreground once, writes nothing else, and goes only after the namespace", func() {
			bp := readyTenant(tenant)
			child := waitChild(widgetGVK, ns, bp)
			route := getRoute(ns, bp)
			policy := waitChild(ingress.BackendTLSPolicyGVK, ns, bp)
			secret := waitSecret(ns, "signing-key")
			before := getTenant(tenant)
			enBefore := getEN(tenant)
			completed := deletionCount()

			Expect(k8sClient.Delete(ctx, before)).To(Succeed())
			deleted := getTenant(tenant)

			By("bumping the generation, so the GenerationChanged predicate passes the deletionTimestamp")
			Expect(deleted.DeletionTimestamp.IsZero()).To(BeFalse())
			Expect(deleted.Generation).To(Equal(before.Generation + 1))

			By("reporting Deleting within seconds, with no other condition, services[] or URL touched")
			Eventually(func() tlmv1alpha1.TenantPhase { return getTenant(tenant).Status.Phase }, 3*time.Second, 50*time.Millisecond).
				Should(Equal(tlmv1alpha1.TenantPhaseDeleting))
			ready := expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionFalse, rollup.ReasonDeleting)
			Expect(ready.Message).To(HavePrefix("deleting: waiting for ExtendedNamespace " + tenant))
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonDeleting)
			st := getTenant(tenant).Status
			Expect(st.URL).To(Equal(before.Status.URL))
			Expect(st.Services).To(Equal(before.Status.Services))
			Expect(meta.FindStatusCondition(st.Conditions, svcCond(bp))).To(Equal(meta.FindStatusCondition(before.Status.Conditions, svcCond(bp))))
			Expect(meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionIngressReady)).
				To(Equal(meta.FindStatusCondition(before.Status.Conditions, tlmv1alpha1.TenantConditionIngressReady)))
			expectOneEvent(tenant, EventDeletionStarted)

			By("deleting the ExtendedNamespace in the foreground, with its UID")
			en := enDeleting(tenant)
			Expect(en.UID).To(Equal(enBefore.UID))

			By("carrying the extended namespace operator's Terminating message into NamespaceReady and TenantReady")
			setTerminating(tenant, "namespace "+ns+" is terminating: "+contentRemaining)
			Eventually(func() string {
				return condOf(tenant, tlmv1alpha1.TenantConditionNamespaceReady).Message
			}, timeout, interval).Should(Equal("ExtendedNamespace " + tenant + ": namespace " + ns + " is terminating: " + contentRemaining))
			Eventually(func() string { return condOf(tenant, tlmv1alpha1.TenantConditionTenantReady).Message }, timeout, interval).
				Should(ContainSubstring(helmFinalizer))

			By("keeping the finalizer, and writing no ExtendedNamespace spec, child, route or Secret, while it waits")
			for range 2 {
				_, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
				Expect(err).NotTo(HaveOccurred())
			}
			Consistently(func(g Gomega) {
				g.Expect(finalizersOf(tenant)).To(Equal([]string{tlmv1alpha1.TenantFinalizer}))
				g.Expect(getEN(tenant).Generation).To(Equal(en.Generation))
				g.Expect(waitChild(widgetGVK, ns, bp).GetResourceVersion()).To(Equal(child.GetResourceVersion()))
				g.Expect(getRoute(ns, bp).GetResourceVersion()).To(Equal(route.GetResourceVersion()))
				g.Expect(waitChild(ingress.BackendTLSPolicyGVK, ns, bp).GetResourceVersion()).To(Equal(policy.GetResourceVersion()))
				g.Expect(waitSecret(ns, "signing-key").ResourceVersion).To(Equal(secret.ResourceVersion))
			}, 2*time.Second, interval).Should(Succeed())
			Expect(faults.deletesOf(tenant)).To(Equal(int32(1)), "a deleting ExtendedNamespace is never deleted again")

			By("waiting on the namespace, still ours, once the ExtendedNamespace is gone")
			releaseEN(tenant)
			Eventually(func() bool { return enGone(tenant) }, timeout, interval).Should(BeTrue())
			Eventually(func() string { return condOf(tenant, tlmv1alpha1.TenantConditionTenantReady).Message }, timeout, interval).
				Should(Equal("deleting: waiting for namespace " + ns + " to be deleted"))
			Consistently(func() []string { return finalizersOf(tenant) }, 2*time.Second, interval).
				Should(Equal([]string{tlmv1alpha1.TenantFinalizer}))

			By("removing the finalizer once the namespace is gone too")
			removeNamespace(ns)
			expectTenantGone(tenant)
			expectOneEvent(tenant, EventDeletionCompleted)
			Expect(tenantEvents(tenant, EventDeletionStarted)).To(HaveLen(1))
			Expect(tenantEvents(tenant, EventDeletionBlocked)).To(BeEmpty())
			Expect(deletionCount()).To(Equal(completed + 1))
		})

		It("deletes nothing on an orphaning delete, and goes once the garbage collector orphans the ExtendedNamespace", func() {
			caseTenant(tenant)
			en := getEN(tenant)
			DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, en))).To(Succeed()) })

			By("deleting with --cascade=orphan, so the API server adds the orphan finalizer")
			Expect(k8sClient.Delete(ctx, getTenant(tenant), client.PropagationPolicy(metav1.DeletePropagationOrphan))).To(Succeed())
			Expect(finalizersOf(tenant)).To(ContainElement(metav1.FinalizerOrphanDependents))
			ready := expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionFalse, rollup.ReasonDeleting)
			Expect(ready.Message).To(Equal("deleting: waiting for the garbage collector to orphan ExtendedNamespace " + tenant))
			Consistently(func(g Gomega) {
				g.Expect(faults.deletesOf(tenant)).To(BeZero())
				g.Expect(getEN(tenant).DeletionTimestamp.IsZero()).To(BeTrue())
				g.Expect(finalizersOf(tenant)).To(ContainElement(tlmv1alpha1.TenantFinalizer))
			}, 2*time.Second, interval).Should(Succeed())

			By("standing in for the garbage collector: our owner reference goes, then the orphan finalizer")
			Eventually(func() error {
				e := getEN(tenant)
				e.OwnerReferences = nil
				return k8sClient.Update(ctx, e)
			}, timeout, interval).Should(Succeed())
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) {
				t.Finalizers = slices.DeleteFunc(t.Finalizers, func(f string) bool { return f == metav1.FinalizerOrphanDependents })
			})
			expectTenantGone(tenant)
			kept := getEN(tenant)
			Expect(kept.UID).To(Equal(en.UID))
			Expect(kept.DeletionTimestamp.IsZero()).To(BeTrue())
			Expect(faults.deletesOf(tenant)).To(BeZero())
		})

		It("leaves an ExtendedNamespace it doesn't control, and removes the finalizer at once", func() {
			foreign := &tlmv1alpha1.ExtendedNamespace{
				ObjectMeta: metav1.ObjectMeta{Name: tenant},
				Spec:       tlmv1alpha1.ExtendedNamespaceSpec{TenantName: tenant, Plan: tlmv1alpha1.PlanFree},
			}
			Expect(k8sClient.Create(ctx, foreign)).To(Succeed())
			DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, foreign))).To(Succeed()) })
			caseTenant(tenant)
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceConflict)

			Expect(k8sClient.Delete(ctx, getTenant(tenant))).To(Succeed())
			expectTenantGone(tenant)
			en := getEN(tenant)
			Expect(en.UID).To(Equal(foreign.UID))
			Expect(en.DeletionTimestamp.IsZero()).To(BeTrue())
			Expect(faults.deletesOf(tenant)).To(BeZero())
		})

		It("removes the finalizer once its ExtendedNamespace is gone when the namespace isn't ours", func() {
			caseTenant(tenant)
			setNamespaceReady(tenant, true, tlmv1alpha1.ExtendedNamespaceReasonReady, "ready")

			Expect(k8sClient.Delete(ctx, getTenant(tenant))).To(Succeed())
			enDeleting(tenant)
			Consistently(func() []string { return finalizersOf(tenant) }, time.Second, interval).
				Should(Equal([]string{tlmv1alpha1.TenantFinalizer}))
			releaseEN(tenant)
			expectTenantGone(tenant)
			namespace := &corev1.Namespace{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespace)).To(Succeed())
			Expect(namespace.DeletionTimestamp.IsZero()).To(BeTrue())
		})

		It("finalizes a Tenant that never got an ExtendedNamespace or a namespace at once", func() {
			faults.applyEN.Store(tenant, errors.New("injected apply failure"))
			DeferCleanup(func() { faults.applyEN.Delete(tenant) })
			caseTenant(tenant)
			expectFinalizers(tenant, tlmv1alpha1.TenantFinalizer)
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonApplyFailed)
			Expect(enGone(tenant)).To(BeTrue())

			Expect(k8sClient.Delete(ctx, getTenant(tenant))).To(Succeed())
			expectTenantGone(tenant)
			Expect(faults.deletesOf(tenant)).To(BeZero())
		})

		It("treats a concurrent removal of the finalizer, or a Tenant already gone, as done", func() {
			t := newTenant(tenant, tlmv1alpha1.PlanFree)
			t.Labels = map[string]string{caseLabel: tenant}
			t.Finalizers = []string{holdFinalizer}
			createTenant(t)
			expectFinalizers(tenant, holdFinalizer, tlmv1alpha1.TenantFinalizer)
			stale := getTenant(tenant)
			Expect(k8sClient.Delete(ctx, stale.DeepCopy())).To(Succeed())
			enDeleting(tenant)

			By("removing our finalizer from under the controller")
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) {
				t.Finalizers = slices.DeleteFunc(t.Finalizers, func(f string) bool { return f == tlmv1alpha1.TenantFinalizer })
			})
			removed, err := reconciler.setFinalizer(ctx, stale.DeepCopy(), false)
			Expect(err).NotTo(HaveOccurred(), "a conflict re-reads and finds nothing to remove")
			Expect(removed).To(BeFalse())
			res, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
			Expect(err).NotTo(HaveOccurred())
			Expect(res).To(Equal(ctrl.Result{}))

			By("finding the Tenant gone")
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Finalizers = nil })
			expectTenantGone(tenant)
			removed, err = reconciler.setFinalizer(ctx, stale.DeepCopy(), false)
			Expect(err).NotTo(HaveOccurred(), "NotFound is no error")
			Expect(removed).To(BeFalse())
			releaseEN(tenant)
		})
	})

	Describe("the deleting gauge", func() {
		It("leaves out a Tenant whose cleanup is done while another finalizer holds it, and says so in its status", func() {
			t := newTenant(tenant, tlmv1alpha1.PlanFree)
			t.Labels = map[string]string{caseLabel: tenant}
			t.Finalizers = []string{holdFinalizer}
			createTenant(t)
			expectFinalizers(tenant, holdFinalizer, tlmv1alpha1.TenantFinalizer)
			base := deletingGauge()

			Expect(k8sClient.Delete(ctx, getTenant(tenant))).To(Succeed())
			enDeleting(tenant)
			Eventually(deletingGauge, timeout, interval).Should(Equal(map[string]float64{
				deletingInProgress: base[deletingInProgress] + 1, deletingBlocked: base[deletingBlocked],
			}))

			releaseEN(tenant)
			expectFinalizers(tenant, holdFinalizer)
			ready := expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionFalse, rollup.ReasonDeleting)
			Expect(ready.Message).To(Equal("deleting: cleanup complete; waiting for finalizers " + holdFinalizer))
			Expect(condOf(tenant, tlmv1alpha1.TenantConditionNamespaceReady).Message).To(Equal("cleanup complete"))
			Eventually(deletingGauge, timeout, interval).Should(Equal(base))
			Consistently(deletingGauge, time.Second, interval).Should(Equal(base))

			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Finalizers = nil })
			expectTenantGone(tenant)
		})

		It("leaves the gauge out, and fails no scrape, when the Tenants can't be listed", func() {
			reg := prometheus.NewPedanticRegistry()
			Expect(reg.Register(DeletingCollector{Reader: failingReader{}})).To(Succeed())
			families, err := reg.Gather()
			Expect(err).NotTo(HaveOccurred())
			Expect(families).To(BeEmpty())
		})
	})

	Describe("a stuck deletion", func() {
		It("reports DeletionBlocked once, survives a restart without repeating an event, and completes after the fix", func() {
			const blockedAfter = 5 * time.Second
			restartManager(blockedAfter)
			DeferCleanup(func() { restartManager(0) })
			bp := readyTenant(tenant)
			// The Helm operator's uninstall finalizer, which a stopped operator never clears.
			child := waitChild(widgetGVK, ns, bp)
			child.SetFinalizers([]string{helmFinalizer})
			Expect(k8sClient.Update(ctx, child)).To(Succeed())
			DeferCleanup(func() {
				if c, err := childOf(widgetGVK, ns, bp); err == nil {
					c.SetFinalizers(nil)
					Expect(client.IgnoreNotFound(k8sClient.Update(ctx, c))).To(Succeed())
				}
			})
			// Other specs' Tenants are gone by now, but we count relative to what is there.
			base := deletingGauge()
			gauge := func(inProgress, blocked float64) map[string]float64 {
				return map[string]float64{deletingInProgress: base[deletingInProgress] + inProgress, deletingBlocked: base[deletingBlocked] + blocked}
			}

			Expect(k8sClient.Delete(ctx, getTenant(tenant))).To(Succeed())
			deadline := getTenant(tenant).DeletionTimestamp.Add(blockedAfter)
			en := enDeleting(tenant)
			setTerminating(tenant, "namespace "+ns+" is terminating: "+contentRemaining)
			enRV := getEN(tenant).ResourceVersion
			Expect(time.Now()).To(BeTemporally("<", deadline.Add(-2*time.Second)),
				"the last ExtendedNamespace write wakes the Tenant well before the deadline")
			Eventually(deletingGauge, time.Until(deadline), interval).Should(Equal(gauge(1, 0)))

			By("turning to DeletionBlocked on its own requeue, within --deletion-blocked-after + 2s, naming the blocking finalizer")
			Eventually(func() string { return condOf(tenant, tlmv1alpha1.TenantConditionTenantReady).Reason },
				time.Until(deadline.Add(2*time.Second)), 50*time.Millisecond).Should(Equal(rollup.ReasonDeletionBlocked))
			Expect(getEN(tenant).ResourceVersion).To(Equal(enRV), "no ExtendedNamespace write woke the Tenant after the delete")
			blocked := expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionFalse, rollup.ReasonDeletionBlocked)
			Expect(blocked.Message).To(ContainSubstring(helmFinalizer))
			Expect(getTenant(tenant).Status.Phase).To(Equal(tlmv1alpha1.TenantPhaseDeleting))
			warnings := expectOneEvent(tenant, EventDeletionBlocked)
			Expect(warnings[0]).To(HavePrefix(corev1.EventTypeWarning + ": "))
			Expect(warnings[0]).To(ContainSubstring(helmFinalizer))
			Eventually(deletingGauge, timeout, interval).Should(Equal(gauge(0, 1)))

			By("restarting the operator mid-deletion")
			restartManager(blockedAfter)
			Consistently(func(g Gomega) {
				g.Expect(tenantEvents(tenant, EventDeletionStarted)).To(HaveLen(1))
				g.Expect(tenantEvents(tenant, EventDeletionBlocked)).To(HaveLen(1))
				g.Expect(getEN(tenant).UID).To(Equal(en.UID))
				g.Expect(condOf(tenant, tlmv1alpha1.TenantConditionTenantReady).Reason).To(Equal(rollup.ReasonDeletionBlocked))
			}, 3*time.Second, interval).Should(Succeed())
			Expect(faults.deletesOf(tenant)).To(Equal(int32(1)))
			Expect(deletingGauge()).To(Equal(gauge(0, 1)))
			c, err := childOf(widgetGVK, ns, bp)
			Expect(err).NotTo(HaveOccurred())
			Expect(c.GetFinalizers()).To(Equal([]string{helmFinalizer}), "no foreign finalizer is removed")

			By("completing once the namespace goes")
			releaseEN(tenant)
			removeNamespace(ns)
			expectTenantGone(tenant)
			expectOneEvent(tenant, EventDeletionCompleted)
			Expect(tenantEvents(tenant, EventDeletionStarted)).To(HaveLen(1))
			Expect(tenantEvents(tenant, EventDeletionBlocked)).To(HaveLen(1))
			Eventually(deletingGauge, timeout, interval).Should(Equal(gauge(0, 0)))
		})
	})
})

// failingReader fails every List, as an unreachable cache does.
type failingReader struct{ client.Reader }

func (failingReader) List(context.Context, client.ObjectList, ...client.ListOption) error {
	return errors.New("injected list failure")
}
