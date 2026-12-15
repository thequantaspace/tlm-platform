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
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

var _ = Describe("Tenant controller", func() {
	var (
		tenant string
		ns     string
	)
	BeforeEach(func() {
		tenant = unique("t")
		ns = tenantNamespace(tenant)
	})

	Describe("create", func() {
		It("creates the ExtendedNamespace first, then the child CR once the namespace is ready (free)", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))

			By("waiting for NamespaceReady with no child CR")
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceProvisioning)
			expectPhase(tenant, tlmv1alpha1.TenantPhasePending)
			Expect(childGone(widgetGVK, ns, alpha.Name)).To(BeTrue())
			expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, rollup.ReasonDependenciesNotReady)
			Expect(condOf(tenant, svcCond(alpha.Name)).Message).To(Equal("waiting for NamespaceReady"))

			en := getEN(tenant)
			t := getTenant(tenant)
			Expect(en.Spec.TenantName).To(Equal(tenant))
			Expect(en.Spec.Plan).To(Equal(tlmv1alpha1.PlanFree))
			Expect(en.Spec.Services).To(Equal([]string{alpha.Name}))
			Expect(en.Annotations).To(HaveKeyWithValue(annotationChildKinds, "example.test/v1/Widget"))
			Expect(en.Labels).To(HaveKeyWithValue(labelManagedBy, FieldOwner))
			Expect(en.Labels).To(HaveKeyWithValue(labelTenant, tenant))
			expectControlledBy(en, t)
			Expect(appliedByUs(en)).To(BeTrue())

			By("creating the child CR with the resolved values once the namespace is ready")
			namespaceReady(tenant)
			child := waitChild(widgetGVK, ns, alpha.Name)
			spec, _, _ := unstructured.NestedMap(child.Object, "spec")
			Expect(spec).To(Equal(map[string]any{
				keyTenantName: tenant, "replicaCount": int64(1), keySize: map[string]any{keyTier: "small"}, "label": "fixed",
			}))
			Expect(child.GetLabels()).To(HaveKeyWithValue(labelService, alpha.Name))
			expectControlledBy(child, t)
			Expect(appliedByUs(child)).To(BeTrue())
			nsReadyAt := condOf(tenant, tlmv1alpha1.TenantConditionNamespaceReady).LastTransitionTime
			Expect(child.GetCreationTimestamp().Time).NotTo(BeTemporally("<", nsReadyAt.Time))

			expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonConditionNotTrue)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseProvisioning)

			By("becoming Ready once the service and the ingress are ready")
			makeReady(widgetGVK, ns, alpha.Name)
			acceptIngress(ns, alpha.Name)
			ready := expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionTrue, rollup.ReasonTenantReady)
			Expect(ready.Message).To(Equal("namespace, 1 services and ingress are ready"))
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)

			t = getTenant(tenant)
			Expect(t.Status.URL).To(Equal("https://" + tenant + "." + testRootDomain))
			Expect(t.Status.ObservedGeneration).To(Equal(t.Generation))
			Expect(t.Status.Services).To(Equal([]tlmv1alpha1.ServiceStatus{{Name: alpha.Name, ReadyReplicas: 1, DesiredReplicas: 1}}))
			for _, c := range t.Status.Conditions {
				Expect(c.ObservedGeneration).To(Equal(t.Generation), c.Type)
				Expect(c.Reason).NotTo(BeEmpty(), c.Type)
				Expect(c.Message).NotTo(BeEmpty(), c.Type)
			}
			Expect(condOf(tenant, tlmv1alpha1.TenantConditionAdminProvisioned)).To(BeNil())
			Expect(t.Status.AdminProvisioned || t.Status.InvitationSent || t.Status.AdminActivated).To(BeFalse())
			Expect(t.Finalizers).To(BeEmpty())
		})
	})

	Describe("update", func() {
		It("follows a plan change into the ExtendedNamespace and the child spec", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)

			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Spec.Plan = tlmv1alpha1.PlanSubscription })
			Eventually(func(g Gomega) {
				en := &tlmv1alpha1.ExtendedNamespace{}
				g.Expect(k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, en)).To(Succeed())
				g.Expect(en.Spec.Plan).To(Equal(tlmv1alpha1.PlanSubscription))
			}, timeout, interval).Should(Succeed())
			// The ExtendedNamespace generation moved, so NamespaceReady waits for its operator.
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceProvisioning)
			namespaceReady(tenant)
			Eventually(func(g Gomega) {
				u, err := childOf(widgetGVK, ns, alpha.Name)
				g.Expect(err).NotTo(HaveOccurred())
				spec, _, _ := unstructured.NestedMap(u.Object, "spec")
				g.Expect(spec).To(HaveKeyWithValue("replicaCount", int64(2)))
				g.Expect(spec).To(HaveKeyWithValue(keySize, map[string]any{keyTier: "large", "burst": true}))
			}, timeout, interval).Should(Succeed())
		})

		It("removes a key that leaves the valueMapping and reaches every Tenant", func() {
			alpha := createBlueprint(unique(bpAlpha))
			other := unique("t")
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			createTenant(newTenant(other, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			namespaceReady(other)
			waitChild(widgetGVK, ns, alpha.Name)
			waitChild(widgetGVK, tenantNamespace(other), alpha.Name)

			updateBlueprint(alpha.Name, func(bp *tlmv1alpha1.ServiceBlueprint) {
				delete(bp.Spec.ValueMapping, "label")
				bp.Spec.ValueMapping[keyLimit] = "plan.replicas"
			})
			for _, n := range []string{ns, tenantNamespace(other)} {
				Eventually(func(g Gomega) {
					u, err := childOf(widgetGVK, n, alpha.Name)
					g.Expect(err).NotTo(HaveOccurred())
					spec, _, _ := unstructured.NestedMap(u.Object, "spec")
					g.Expect(spec).NotTo(HaveKey("label"))
					g.Expect(spec).To(HaveKeyWithValue(keyLimit, int64(1)))
				}, timeout, interval).Should(Succeed())
			}
		})
	})

	Describe("dependency not ready", func() {
		It("creates a dependent only after its dependency's ServiceReady=True is recorded", func() {
			alpha := createBlueprint(unique(bpAlpha))
			beta := createBlueprint(unique(tierBeta), dependsOn(alpha.Name))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)

			waitChild(widgetGVK, ns, alpha.Name)
			c := expectCond(tenant, svcCond(beta.Name), metav1.ConditionFalse, rollup.ReasonDependenciesNotReady)
			Expect(c.Message).To(Equal("waiting for: " + alpha.Name))
			Consistently(func() bool { return childGone(widgetGVK, ns, beta.Name) }, time.Second, interval).Should(BeTrue())

			By("Deployed=True alone does not make the dependency ready")
			deployed(widgetGVK, ns, alpha.Name, "Deployment/"+alpha.Name)
			expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonWorkloadsNotReady)
			Consistently(func() bool { return childGone(widgetGVK, ns, beta.Name) }, time.Second, interval).Should(BeTrue())

			By("the rolled-out Deployment makes it ready, and the dependent follows")
			setDeployment(ns, alpha.Name, 1)
			alphaReady := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
			child := waitChild(widgetGVK, ns, beta.Name)
			Expect(child.GetCreationTimestamp().Time).NotTo(BeTemporally("<", alphaReady.LastTransitionTime.Time),
				"the dependent predates its dependency's ServiceReady transition")
		})

		It("creates an unblocked dependent promptly while another blueprint keeps failing", func() {
			createBlueprint(unique("echo"), target("apps.example.test/v1alpha1", "EchoThing"))
			alpha := createBlueprint(unique(bpAlpha))
			beta := createBlueprint(unique("beta"), dependsOn(alpha.Name))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)

			// Every reconcile fails on the unserved target; each event adds to the Tenant's backoff.
			for i := range 25 {
				updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{"attempt": fmt.Sprint(i)} })
				time.Sleep(100 * time.Millisecond)
			}
			makeReady(widgetGVK, ns, alpha.Name)
			Eventually(func() bool { return childGone(widgetGVK, ns, beta.Name) }, 5*time.Second, interval).Should(BeFalse())
		})

		It("keeps an existing dependent unchanged while its dependency is unready", func() {
			alpha := createBlueprint(unique(bpAlpha))
			beta := createBlueprint(unique(tierBeta), dependsOn(alpha.Name))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			makeReady(widgetGVK, ns, beta.Name)
			expectCond(tenant, svcCond(beta.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)

			setDeployment(ns, alpha.Name, 0)
			expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonWorkloadsNotReady)
			updateBlueprint(beta.Name, func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.ValueMapping["label"] = "changed" })

			Eventually(func() string { return condOf(tenant, svcCond(beta.Name)).Message }, timeout, interval).
				Should(HaveSuffix("; spec update waiting for: " + alpha.Name))
			Expect(condOf(tenant, svcCond(beta.Name)).Status).To(Equal(metav1.ConditionTrue))
			u, err := childOf(widgetGVK, ns, beta.Name)
			Expect(err).NotTo(HaveOccurred())
			Expect(u.Object["spec"]).To(HaveKeyWithValue("label", "fixed"))

			setDeployment(ns, alpha.Name, 1)
			Eventually(func() any {
				u, _ := childOf(widgetGVK, ns, beta.Name)
				return u.Object["spec"]
			}, timeout, interval).Should(HaveKeyWithValue("label", "changed"))
		})
	})

	Describe("catalog changes", func() {
		It("picks up an added blueprint", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)

			gamma := createBlueprint(unique("gamma"))
			Eventually(func() []string { return getEN(tenant).Spec.Services }, timeout, interval).
				Should(Equal([]string{alpha.Name, gamma.Name}))
			// The new service changes the ExtendedNamespace, so its operator reports Ready again first.
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceProvisioning)
			Expect(childGone(widgetGVK, ns, gamma.Name)).To(BeTrue())
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, gamma.Name)
			expectCond(tenant, svcCond(gamma.Name), metav1.ConditionFalse, readiness.ReasonConditionNotTrue)
		})

		It("keeps reporting existing services while the namespace re-provisions for a newly enabled blueprint", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
			beta := createBlueprint(unique(tierBeta), optIn())
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			acceptIngress(ns, alpha.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
			before := getTenant(tenant).Status.Conditions
			kept := []string{svcCond(alpha.Name), tlmv1alpha1.TenantConditionIngressReady}

			statuses := recordStatuses(tenant)
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) {
				t.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{beta.Name: feature(true, nil)}
			})
			Eventually(func() []string { return getEN(tenant).Spec.Services }, timeout, interval).
				Should(ConsistOf(alpha.Name, beta.Name))
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceProvisioning)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseProvisioning)
			c := expectCond(tenant, svcCond(beta.Name), metav1.ConditionFalse, rollup.ReasonDependenciesNotReady)
			Expect(c.Message).To(Equal("waiting for NamespaceReady"))
			Expect(childGone(widgetGVK, ns, beta.Name)).To(BeTrue())

			namespaceReady(tenant)
			makeReady(widgetGVK, ns, beta.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)

			for _, st := range statuses() {
				for _, condType := range kept {
					now := meta.FindStatusCondition(st.Conditions, condType)
					was := meta.FindStatusCondition(before, condType)
					Expect(now).NotTo(BeNil(), condType)
					Expect(now.Status).To(Equal(metav1.ConditionTrue), "%s in a write with phase %s", condType, st.Phase)
					Expect(now.LastTransitionTime).To(Equal(was.LastTransitionTime), condType)
				}
				Expect(st.Phase).NotTo(Equal(tlmv1alpha1.TenantPhaseDegraded))
			}
			Expect(statuses()).NotTo(BeEmpty())
			Expect(meta.IsStatusConditionTrue(getTenant(tenant).Status.Conditions, svcCond(beta.Name))).To(BeTrue())
		})

		It("moves a Ready tenant through Provisioning, never Degraded, when a blueprint is added", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)

			phases := recordPhases(tenant)
			gamma := createBlueprint(unique("gamma"))
			Eventually(func() []string { return getEN(tenant).Spec.Services }, timeout, interval).
				Should(Equal([]string{alpha.Name, gamma.Name}))
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceProvisioning)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseProvisioning)
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, gamma.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)

			seen := phases()
			Expect(seen).To(ContainElement(tlmv1alpha1.TenantPhaseProvisioning))
			Expect(seen).NotTo(ContainElement(tlmv1alpha1.TenantPhaseDegraded), "phases seen: %v", seen)
			Expect(seen).NotTo(ContainElement(tlmv1alpha1.TenantPhasePending), "phases seen: %v", seen)
			Expect(seen[len(seen)-1]).To(Equal(tlmv1alpha1.TenantPhaseReady))
		})

		It("prunes the child, condition and services entry of a removed blueprint", func() {
			alpha := createBlueprint(unique(bpAlpha))
			gamma := createBlueprint(unique("gamma"))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, gamma.Name)
			expectCond(tenant, svcCond(gamma.Name), metav1.ConditionFalse, readiness.ReasonConditionNotTrue)

			Expect(k8sClient.Delete(ctx, gamma)).To(Succeed())
			expectNoChild(widgetGVK, ns, gamma.Name)
			Eventually(func() *metav1.Condition { return condOf(tenant, svcCond(gamma.Name)) }, timeout, interval).Should(BeNil())
			Eventually(func() []tlmv1alpha1.ServiceStatus { return getTenant(tenant).Status.Services }, timeout, interval).
				Should(Equal([]tlmv1alpha1.ServiceStatus{{Name: alpha.Name}}))
			Eventually(func() []string { return getEN(tenant).Spec.Services }, timeout, interval).Should(Equal([]string{alpha.Name}))
			Expect(childGone(widgetGVK, ns, alpha.Name)).To(BeFalse())
		})

		It("keeps the live child when a blueprint bumps its target version", func() {
			alpha := createBlueprint(unique(bpAlpha), target(exampleV1, kindDoodad))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			uid := waitChild(doodadV1, ns, alpha.Name).GetUID()

			updateBlueprint(alpha.Name, func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Target = tlmv1alpha1.BlueprintTarget{APIVersion: "example.test/v2", Kind: kindDoodad}
			})
			Eventually(func() string { return getEN(tenant).Annotations[annotationChildKinds] }, timeout, interval).
				Should(Equal("example.test/v2/Doodad"))
			Consistently(func() types.UID {
				u, err := childOf(doodadV2, ns, alpha.Name)
				if err != nil {
					return ""
				}
				return u.GetUID()
			}, 2*time.Second, interval).Should(Equal(uid))
		})

		It("keeps the child of a blueprint whose target stops resolving", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			uid := waitChild(widgetGVK, ns, alpha.Name).GetUID()

			updateBlueprint(alpha.Name, func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Target = tlmv1alpha1.BlueprintTarget{APIVersion: "example.test/v9", Kind: kindWidget}
			})
			expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, rollup.ReasonTargetKindNotServed)
			Consistently(func() types.UID {
				u, err := childOf(widgetGVK, ns, alpha.Name)
				if err != nil {
					return ""
				}
				return u.GetUID()
			}, 2*time.Second, interval).Should(Equal(uid))
			Expect(getEN(tenant).Annotations[annotationChildKinds]).To(Equal("example.test/v1/Widget"))
		})

		It("prunes the old kind when a blueprint changes its target kind", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)

			updateBlueprint(alpha.Name, func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Target = tlmv1alpha1.BlueprintTarget{APIVersion: exampleV1, Kind: kindGizmo}
			})
			waitChild(gizmoGVK, ns, alpha.Name)
			expectNoChild(widgetGVK, ns, alpha.Name)
			Eventually(func() string { return getEN(tenant).Annotations[annotationChildKinds] }, timeout, interval).
				Should(Equal("example.test/v1/Gizmo"))
		})
	})

	Describe("features", func() {
		It("follows a feature disabled and enabled, in both directions of defaultEnablement", func() {
			out := createBlueprint(unique(bpAlpha))
			in := createBlueprint(unique(tierBeta), optIn(), mapping(map[string]string{
				keyTenantName: "tenant.name", keyLimit: "features." + "PLACEHOLDER" + ".parameters.limit",
			}))
			updateBlueprint(in.Name, func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.ValueMapping[keyLimit] = "features." + in.Name + ".parameters.limit"
				bp.Spec.Parameters = map[string]tlmv1alpha1.ParameterSpec{keyLimit: {Type: tlmv1alpha1.ParameterTypeInteger,
					Default: jsonValue(50)}}
			})
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, out.Name)
			Consistently(func() bool { return childGone(widgetGVK, ns, in.Name) }, time.Second, interval).Should(BeTrue())
			Expect(condOf(tenant, svcCond(in.Name))).To(BeNil())

			By("enabling the optIn blueprint and disabling the optOut one")
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) {
				t.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{
					out.Name: feature(false, nil),
					in.Name:  feature(true, map[string]any{keyLimit: 80}),
				}
			})
			servicesChanged(tenant, in.Name)
			child := waitChild(widgetGVK, ns, in.Name)
			Expect(child.Object["spec"]).To(HaveKeyWithValue(keyLimit, int64(80)))
			expectNoChild(widgetGVK, ns, out.Name)

			By("dropping the parameter falls back to the blueprint default")
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Spec.Features[in.Name] = feature(true, nil) })
			servicesChanged(tenant, in.Name)
			Eventually(func() any {
				u, _ := childOf(widgetGVK, ns, in.Name)
				return u.Object["spec"]
			}, timeout, interval).Should(HaveKeyWithValue(keyLimit, int64(50)))

			By("enabling the optOut blueprint again")
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Spec.Features[out.Name] = feature(true, nil) })
			servicesChanged(tenant, out.Name, in.Name)
			waitChild(widgetGVK, ns, out.Name)
		})

		It("ignores a feature key that matches no blueprint", func() {
			alpha := createBlueprint(unique(bpAlpha))
			t := newTenant(tenant, tlmv1alpha1.PlanFree)
			t.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{"no-such-blueprint": feature(true, nil)}
			createTenant(t)
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)
			Expect(getEN(tenant).Spec.Services).To(Equal([]string{alpha.Name}))
			Expect(condOf(tenant, "NoSuchBlueprintServiceReady")).To(BeNil())
		})

		It("holds a dependent back when its dependency does not apply", func() {
			alpha := createBlueprint(unique(bpAlpha))
			beta := createBlueprint(unique(tierBeta), dependsOn(alpha.Name))
			t := newTenant(tenant, tlmv1alpha1.PlanFree)
			t.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{alpha.Name: feature(false, nil)}
			createTenant(t)
			namespaceReady(tenant)

			c := expectCond(tenant, svcCond(beta.Name), metav1.ConditionFalse, rollup.ReasonDependencyNotApplicable)
			Expect(c.Message).To(Equal("depends on " + alpha.Name + ", which does not apply to this tenant"))
			Consistently(func() bool { return childGone(widgetGVK, ns, beta.Name) }, time.Second, interval).Should(BeTrue())
			expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)
		})

		It("applies a blueprint whose tenantSelector matches once the label is added", func() {
			alpha := createBlueprint(unique(bpAlpha), func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchLabels: map[string]string{keyTier: tierBeta}}
			})
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			Consistently(func() bool { return childGone(widgetGVK, ns, alpha.Name) }, time.Second, interval).Should(BeTrue())

			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{keyTier: tierBeta} })
			servicesChanged(tenant, alpha.Name)
			waitChild(widgetGVK, ns, alpha.Name)
		})
	})

	Describe("drift", func() {
		It("recreates a child CR deleted by hand", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			child := waitChild(widgetGVK, ns, alpha.Name)
			uid := child.GetUID()

			Expect(k8sClient.Delete(ctx, child)).To(Succeed())
			Eventually(func() types.UID {
				u, err := childOf(widgetGVK, ns, alpha.Name)
				if err != nil {
					return ""
				}
				return u.GetUID()
			}, timeout, interval).ShouldNot(Or(BeEmpty(), Equal(uid)))
		})

		It("reverts a hand edit to a field it owns", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			child := waitChild(widgetGVK, ns, alpha.Name)

			Expect(unstructured.SetNestedField(child.Object, "edited", "spec", "label")).To(Succeed())
			Expect(k8sClient.Update(ctx, child)).To(Succeed())
			Eventually(func() any {
				u, _ := childOf(widgetGVK, ns, alpha.Name)
				return u.Object["spec"]
			}, timeout, interval).Should(HaveKeyWithValue("label", "fixed"))
		})
	})

	Describe("delete", func() {
		It("sets owner references on everything it writes and does nothing for a deleted Tenant", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			child := waitChild(widgetGVK, ns, alpha.Name)
			route := getRoute(ns, alpha.Name)
			policy := waitChild(ingress.BackendTLSPolicyGVK, ns, alpha.Name)
			t := getTenant(tenant)

			// envtest runs no garbage collector, so we check its inputs.
			for _, o := range []metav1.Object{getEN(tenant), child, route, policy} {
				expectControlledBy(o, t)
				Expect(appliedByUs(o)).To(BeTrue(), o.GetName())
			}

			Expect(k8sClient.Delete(ctx, t)).To(Succeed())
			Eventually(func() bool {
				return apierrors.IsNotFound(k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, &tlmv1alpha1.Tenant{}))
			}, timeout, interval).Should(BeTrue())
			res, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
			Expect(err).NotTo(HaveOccurred())
			Expect(res).To(Equal(ctrl.Result{}))
		})
	})

	Describe("configuration failures", func() {
		It("reports a dependsOn cycle on every member and recovers when it is removed", func() {
			x := unique("x")
			y := unique("y")
			createBlueprint(x, dependsOn(y))
			createBlueprint(y, dependsOn(x))
			z := createBlueprint(unique("z"), dependsOn(x))
			free := createBlueprint(unique("free"))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)

			for _, n := range []string{x, y} {
				c := expectCond(tenant, svcCond(n), metav1.ConditionFalse, rollup.ReasonDependencyCycle)
				Expect(c.Message).To(Equal("dependsOn cycle: " + x + ", " + y))
			}
			Eventually(func() string { return condOf(tenant, svcCond(z.Name)).Message }, timeout, interval).
				Should(Equal("waiting for: " + x + " (in a dependsOn cycle)"))
			expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionFalse, rollup.ReasonServicesNotReady)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)
			waitChild(widgetGVK, ns, free.Name)

			_, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
			Expect(err).To(MatchError(errConfiguration))

			updateBlueprint(y, func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.DependsOn = nil })
			waitChild(widgetGVK, ns, y)
			expectCond(tenant, svcCond(x), metav1.ConditionFalse, rollup.ReasonDependenciesNotReady)
		})

		It("reports a target kind that is not served and reconciles the other blueprints", func() {
			alpha := createBlueprint(unique(bpAlpha))
			echo := createBlueprint(unique("echo"), target("apps.example.test/v1alpha1", "EchoThing"))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)

			c := expectCond(tenant, svcCond(echo.Name), metav1.ConditionFalse, rollup.ReasonTargetKindNotServed)
			Expect(c.Message).To(Equal("target apps.example.test/v1alpha1 EchoThing is not served by the API server"))
			waitChild(widgetGVK, ns, alpha.Name)
			Expect(getEN(tenant).Spec.Services).To(ContainElement(echo.Name))
		})

		It("reports an invalid tenantSelector, a failing valueMapping and a strict apply failure per blueprint", func() {
			invalid := createBlueprint(unique("bad"), func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{
					{Key: keyTier, Operator: "Sideways"}}}
			})
			unmapped := createBlueprint(unique("unmapped"), mapping(map[string]string{keyLimit: "plan.missing"}))
			strict := createBlueprint(unique("strict"), mapping(map[string]string{"notInSchema": "x"}))
			ok := createBlueprint(unique("ok"))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)

			c := expectCond(tenant, svcCond(invalid.Name), metav1.ConditionFalse, rollup.ReasonBlueprintInvalid)
			Expect(c.Message).To(HavePrefix("blueprint " + invalid.Name + ": invalid tenantSelector:"))
			c = expectCond(tenant, svcCond(unmapped.Name), metav1.ConditionFalse, rollup.ReasonValueMappingFailed)
			Expect(c.Message).To(Equal(`valueMapping: limit: plan has no key "missing"`))
			c = expectCond(tenant, svcCond(strict.Name), metav1.ConditionFalse, rollup.ReasonApplyFailed)
			Expect(c.Message).To(ContainSubstring("notInSchema"))
			waitChild(widgetGVK, ns, ok.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)
		})

		It("refuses to take over a child CR or an ExtendedNamespace it does not control", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			child := waitChild(widgetGVK, ns, alpha.Name)

			foreign := &unstructured.Unstructured{}
			foreign.SetGroupVersionKind(widgetGVK)
			foreign.SetNamespace(ns)
			foreign.SetName(unique("taken"))
			Expect(k8sClient.Create(ctx, foreign)).To(Succeed())
			taken := createBlueprint(foreign.GetName())
			Eventually(func() []string { return getEN(tenant).Spec.Services }, timeout, interval).Should(ContainElement(taken.Name))
			namespaceReady(tenant)
			c := expectCond(tenant, svcCond(taken.Name), metav1.ConditionFalse, rollup.ReasonChildConflict)
			Expect(c.Message).To(Equal("Widget " + ns + "/" + taken.Name + " exists and is not controlled by this Tenant"))
			Expect(childGone(widgetGVK, ns, alpha.Name)).To(BeFalse())
			_ = child

			other := unique("t")
			Expect(k8sClient.Create(ctx, &tlmv1alpha1.ExtendedNamespace{
				ObjectMeta: metav1.ObjectMeta{Name: other},
				Spec:       tlmv1alpha1.ExtendedNamespaceSpec{TenantName: other, Plan: tlmv1alpha1.PlanFree},
			})).To(Succeed())
			DeferCleanup(func() {
				Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, &tlmv1alpha1.ExtendedNamespace{ObjectMeta: metav1.ObjectMeta{Name: other}}))).To(Succeed())
			})
			createTenant(newTenant(other, tlmv1alpha1.PlanFree))
			c = expectCond(other, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceConflict)
			Expect(c.Message).To(Equal("ExtendedNamespace " + other + " exists and is not controlled by this Tenant"))
			Expect(getEN(other).OwnerReferences).To(BeEmpty())
			expectPhase(other, tlmv1alpha1.TenantPhaseDegraded)
		})

		It("reports NamespaceFailed when the ExtendedNamespace operator fails", func() {
			createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			setNamespaceReady(tenant, false, tlmv1alpha1.ExtendedNamespaceReasonApplyFailed, "applying desired state: denied")
			c := expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceFailed)
			Expect(c.Message).To(Equal("ExtendedNamespace " + tenant + ": ApplyFailed: applying desired state: denied"))
			expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)
		})
	})

	Describe("readiness", func() {
		It("reports Irreconcilable=True even while Deployed=True", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			expectCond(tenant, svcCond(alpha.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)

			setChildStatus(widgetGVK, ns, alpha.Name, []any{helmCondition(condDeployed, statusTrue), helmCondition("Irreconcilable", statusTrue)},
				"Deployment/"+alpha.Name)
			c := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonIrreconcilable)
			Expect(c.Message).To(Equal("Widget " + alpha.Name + ": Irreconcilable: Irreconcilable True"))
		})

		It("waits for a Deployment to roll out after Deployed=True", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)
			setDeployment(ns, alpha.Name, 0)
			deployed(widgetGVK, ns, alpha.Name, "Deployment/"+alpha.Name)

			c := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonWorkloadsNotReady)
			Expect(c.Message).To(Equal("Widget " + alpha.Name + ": deployment/" + alpha.Name + " 0/1 ready, 1/1 updated"))
			setDeployment(ns, alpha.Name, 1)
			c = expectCond(tenant, svcCond(alpha.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
			Expect(c.Message).To(Equal("Widget " + alpha.Name + ": Deployed is True; 1 workloads rolled out (1/1 replicas)"))
		})

		It("counts the Ready condition of a readinessKinds object in the release", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)
			gadget := &unstructured.Unstructured{}
			gadget.SetGroupVersionKind(gadgetGVK)
			gadget.SetNamespace(ns)
			gadget.SetName("store")
			Expect(k8sClient.Create(ctx, gadget)).To(Succeed())
			deployed(widgetGVK, ns, alpha.Name, "Gadget/store")

			c := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonWorkloadsNotReady)
			Expect(c.Message).To(HaveSuffix("gadget.example.test/store has no Ready condition"))

			setGadgetReady(ns, "store", statusFalse)
			Eventually(func() string { return condOf(tenant, svcCond(alpha.Name)).Message }, timeout, interval).
				Should(HaveSuffix("gadget.example.test/store Ready=False (Test)"))

			setGadgetReady(ns, "store", statusTrue)
			expectCond(tenant, svcCond(alpha.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
		})

		It("waits for a StatefulSet's revision update", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)
			setStatefulSet(ns, alpha.Name, "rev-1", "rev-2")
			deployed(widgetGVK, ns, alpha.Name, "StatefulSet/"+alpha.Name)
			c := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonWorkloadsNotReady)
			Expect(c.Message).To(ContainSubstring("statefulset/" + alpha.Name + " 2/2 ready, 2/2 updated, revision update in progress"))

			setStatefulSet(ns, alpha.Name, "rev-2", "rev-2")
			c = expectCond(tenant, svcCond(alpha.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
			Expect(c.Message).To(HaveSuffix("(2/2 replicas)"))
			Expect(getTenant(tenant).Status.Services).To(Equal([]tlmv1alpha1.ServiceStatus{{Name: alpha.Name, ReadyReplicas: 2, DesiredReplicas: 2}}))
		})

		It("shows Provisioning, never Degraded, while a valueMapping edit rolls a service out", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)

			phases := recordPhases(tenant)
			updateBlueprint(alpha.Name, func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.ValueMapping["label"] = "edited" })
			Eventually(func() any {
				u, _ := childOf(widgetGVK, ns, alpha.Name)
				return u.Object["spec"]
			}, timeout, interval).Should(HaveKeyWithValue("label", "edited"))

			rollDeployment(ns, alpha.Name)
			c := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonWorkloadsNotReady)
			Expect(c.Message).To(ContainSubstring("0/1 ready"))
			expectPhase(tenant, tlmv1alpha1.TenantPhaseProvisioning)

			setDeployment(ns, alpha.Name, 1)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
			seen := phases()
			Expect(seen).NotTo(ContainElement(tlmv1alpha1.TenantPhaseDegraded), "phases seen: %v", seen)
			Expect(seen).To(ContainElement(tlmv1alpha1.TenantPhaseProvisioning))
		})

		It("moves a Ready tenant to Degraded when a service stops being ready, and back", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
			Expect(condOf(tenant, tlmv1alpha1.TenantConditionIngressReady).Reason).To(Equal(ingress.ReasonNoIngressPaths))

			setDeployment(ns, alpha.Name, 0)
			expectCond(tenant, tlmv1alpha1.TenantConditionTenantReady, metav1.ConditionFalse, rollup.ReasonServicesNotReady)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)

			setDeployment(ns, alpha.Name, 1)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
		})
	})

	Describe("ingress", func() {
		It("applies one route per routed blueprint, waits for route and policy status, then reports RouteAccepted", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha"),
				tlmv1alpha1.IngressPath{Path: "/alpha/[^/]+/items", PathType: tlmv1alpha1.IngressPathTypeRegularExpression, ServicePort: 8443}))
			beta := createBlueprint(unique(tierBeta), routes(tlmv1alpha1.IngressPath{Path: "/b", PathType: tlmv1alpha1.IngressPathTypePathPrefix, ServicePort: 9443}))
			quiet := createBlueprint(unique("quiet"))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)

			route := getRoute(ns, alpha.Name)
			Expect(route.GetLabels()).To(Equal(serviceLabels(tenant, alpha.Name)))
			spec, _, _ := unstructured.NestedMap(route.Object, "spec")
			Expect(spec["hostnames"]).To(Equal([]any{tenant + "." + testRootDomain}))
			Expect(spec["parentRefs"]).To(Equal([]any{map[string]any{keyGroup: gatewayAPIGroup, keyKind: kindGateway,
				keyNamespace: testGateway.Namespace, keyName: testGateway.Name, "sectionName": "https"}}))
			rules := routeRules(ns, alpha.Name)
			Expect(rules).To(HaveLen(2))
			Expect(rules[0]).To(HaveKeyWithValue(keyName, alpha.Name+"-alpha"))
			Expect(rules[1]).To(HaveKeyWithValue(keyName, alpha.Name+"-alpha-items"))
			getRoute(ns, beta.Name)
			Expect(routeRules(ns, beta.Name)).To(ConsistOf(HaveKeyWithValue("backendRefs", ConsistOf(And(
				HaveKeyWithValue(keyKind, "Service"), HaveKeyWithValue(keyName, beta.Name), HaveKeyWithValue("port", int64(9443)))))))
			Expect(childGone(ingress.HTTPRouteGVK, ns, quiet.Name)).To(BeTrue())

			policy := waitChild(ingress.BackendTLSPolicyGVK, ns, alpha.Name)
			pspec, _, _ := unstructured.NestedMap(policy.Object, "spec")
			Expect(pspec).To(Equal(map[string]any{
				"targetRefs": []any{map[string]any{keyGroup: "", keyKind: "Service", keyName: alpha.Name}},
				"validation": map[string]any{
					"caCertificateRefs": []any{map[string]any{keyGroup: "", keyKind: "Secret", keyName: alpha.Name + "-tls"}},
					"hostname":          alpha.Name + "." + ns + ".svc.cluster.local",
				},
			}))
			Expect(policy.GetLabels()).To(HaveKeyWithValue(labelService, alpha.Name))
			Expect(childGone(ingress.BackendTLSPolicyGVK, ns, quiet.Name)).To(BeTrue())

			expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonRoutePending)
			setRouteStatus(ns, alpha.Name, statusTrue, statusFalse, "BackendNotFound")
			c := expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonRoutePending)
			Expect(c.Message).To(HavePrefix("HTTPRoute " + ns + "/"))
			setRouteStatus(ns, alpha.Name, statusTrue, statusTrue, "ResolvedRefs")
			Eventually(func() string { return condOf(tenant, tlmv1alpha1.TenantConditionIngressReady).Message }, timeout, interval).
				Should(HavePrefix("HTTPRoute " + ns + "/" + beta.Name + " has no status"))
			setRouteStatus(ns, beta.Name, statusTrue, statusTrue, "ResolvedRefs")
			expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonBackendTLSPolicyPending)

			setPolicyStatus(ns, alpha.Name, statusTrue)
			setPolicyStatus(ns, beta.Name, statusFalse)
			expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonBackendTLSPolicyNotAccepted)
			setPolicyStatus(ns, beta.Name, statusTrue)
			c = expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionTrue, ingress.ReasonRouteAccepted)
			Expect(c.Message).To(Equal("2 HTTPRoutes accepted by gateway-system/shared (listener https); 2 BackendTLSPolicies accepted"))

			setRouteStatus(ns, beta.Name, statusFalse, statusTrue, "ResolvedRefs")
			c = expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonRouteNotAccepted)
			Expect(c.Message).To(HavePrefix("HTTPRoute " + ns + "/" + beta.Name + ": Accepted=False"))

			By("removing a routed blueprint removes its route and policy and leaves the other route alone")
			alphaRV := getRoute(ns, alpha.Name).GetResourceVersion()
			Expect(k8sClient.Delete(ctx, beta)).To(Succeed())
			servicesChanged(tenant, alpha.Name, quiet.Name)
			expectNoChild(ingress.BackendTLSPolicyGVK, ns, beta.Name)
			expectNoChild(ingress.HTTPRouteGVK, ns, beta.Name)
			Expect(getRoute(ns, alpha.Name).GetResourceVersion()).To(Equal(alphaRV))

			By("removing the last routed blueprint removes its route")
			Expect(k8sClient.Delete(ctx, alpha)).To(Succeed())
			servicesChanged(tenant, quiet.Name)
			expectNoChild(ingress.HTTPRouteGVK, ns, alpha.Name)
			expectNoChild(ingress.BackendTLSPolicyGVK, ns, alpha.Name)
			expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionTrue, ingress.ReasonNoIngressPaths)
		})

		It("does not modify another blueprint's HTTPRoute when a routed blueprint is added", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha"), exactPath("/zz")))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			acceptIngress(ns, alpha.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
			before := getRoute(ns, alpha.Name).GetResourceVersion()

			// Its paths sort between alpha's, which used to shift alpha's rule indexes.
			beta := createBlueprint(unique(tierBeta), routes(exactPath("/mm"), exactPath("/b")))
			servicesChanged(tenant, alpha.Name, beta.Name)
			getRoute(ns, beta.Name)
			Consistently(func() string { return getRoute(ns, alpha.Name).GetResourceVersion() }, 2*time.Second, interval).
				Should(Equal(before))
		})

		It("prunes the single tenant route of earlier builds", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			getRoute(ns, alpha.Name)

			legacy := &unstructured.Unstructured{}
			legacy.SetGroupVersionKind(ingress.HTTPRouteGVK)
			legacy.SetNamespace(ns)
			legacy.SetName("tenant")
			legacy.SetLabels(tenantLabels(tenant))
			legacy.SetOwnerReferences([]metav1.OwnerReference{ownerRef(getTenant(tenant))})
			legacy.Object["spec"] = map[string]any{}
			Expect(k8sClient.Create(ctx, legacy)).To(Succeed())
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{"upgrade": "1"} })
			expectNoChild(ingress.HTTPRouteGVK, ns, "tenant")
			Expect(childGone(ingress.HTTPRouteGVK, ns, alpha.Name)).To(BeFalse())
		})

		It("keeps the first blueprint by name for a path two blueprints declare", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/same")))
			beta := createBlueprint(unique(tierBeta), routes(exactPath("/same")))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			c := expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonPathConflict)
			Expect(c.Message).To(Equal("path /same (Exact) is declared by " + alpha.Name + " and " + beta.Name + "; kept " + alpha.Name))
			Eventually(func() []any { return routeRules(ns, alpha.Name) }, timeout, interval).Should(HaveLen(1))
			Expect(childGone(ingress.HTTPRouteGVK, ns, beta.Name)).To(BeTrue())
		})

		It("refuses to take over an HTTPRoute it does not control", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
			Expect(k8sClient.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}})).To(Succeed())
			foreign := &unstructured.Unstructured{}
			foreign.SetGroupVersionKind(ingress.HTTPRouteGVK)
			foreign.SetNamespace(ns)
			foreign.SetName(alpha.Name)
			foreign.Object["spec"] = map[string]any{}
			Expect(k8sClient.Create(ctx, foreign)).To(Succeed())

			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			c := expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionFalse, ingress.ReasonRouteConflict)
			Expect(c.Message).To(Equal("HTTPRoute " + ns + "/" + alpha.Name + " exists and is not controlled by this Tenant"))
			expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)
		})

		It("reports NoIngressPaths when no applicable blueprint declares ingress", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			c := expectCond(tenant, tlmv1alpha1.TenantConditionIngressReady, metav1.ConditionTrue, ingress.ReasonNoIngressPaths)
			Expect(c.Message).To(Equal("no applicable blueprint declares spec.ingress"))
			Expect(childGone(ingress.HTTPRouteGVK, ns, alpha.Name)).To(BeTrue())
		})
	})

	Describe("restart", func() {
		It("prunes a recorded child kind that no blueprint names any more", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, alpha.Name)
			t := getTenant(tenant)

			// What an earlier operator process left behind: a child of a kind whose blueprint is gone,
			// recorded on the ExtendedNamespace.
			relic := &unstructured.Unstructured{}
			relic.SetGroupVersionKind(relicGVK)
			relic.SetNamespace(ns)
			relic.SetName("gone")
			relic.SetLabels(serviceLabels(tenant, "gone"))
			relic.SetOwnerReferences([]metav1.OwnerReference{ownerRef(t)})
			Expect(k8sClient.Create(ctx, relic)).To(Succeed())
			Eventually(func() error {
				en := getEN(tenant)
				en.Annotations[annotationChildKinds] = "example.test/v1/Relic,example.test/v1/Widget"
				return k8sClient.Update(ctx, en)
			}, timeout, interval).Should(Succeed())
			updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{"restart": "1"} })

			expectNoChild(relicGVK, ns, "gone")
			Eventually(func() string { return getEN(tenant).Annotations[annotationChildKinds] }, timeout, interval).
				Should(Equal("example.test/v1/Widget"))
			Expect(childGone(widgetGVK, ns, alpha.Name)).To(BeFalse())
		})
	})

	Describe("status writes", func() {
		It("corrects the stored status even when its cached view of the Tenant lags", func() {
			alpha := createBlueprint(unique(bpAlpha))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
			cached := getTenant(tenant)

			// The stored status falls behind what the cluster now shows, as after a restart mid-change.
			// Status writes don't trigger a reconcile, so nothing heals it on its own.
			Eventually(func() error {
				t := getTenant(tenant)
				t.Status.Phase = tlmv1alpha1.TenantPhaseProvisioning
				meta.SetStatusCondition(&t.Status.Conditions, metav1.Condition{Type: tlmv1alpha1.TenantConditionTenantReady,
					Status: metav1.ConditionFalse, Reason: rollup.ReasonIngressNotReady, Message: "not ready: IngressReady", ObservedGeneration: t.Generation})
				return k8sClient.Status().Update(ctx, t)
			}, timeout, interval).Should(Succeed())
			Consistently(func() tlmv1alpha1.TenantPhase { return getTenant(tenant).Status.Phase }, time.Second, interval).
				Should(Equal(tlmv1alpha1.TenantPhaseProvisioning))

			// A reconcile whose cache still holds the earlier Ready Tenant computes Ready, equal to that copy.
			lagging := &Reconciler{
				Client: staleTenantClient{Client: reconciler.Client, tenant: cached}, APIReader: reconciler.APIReader,
				Scheme: reconciler.Scheme, Mapper: reconciler.Mapper, Config: reconciler.Config, Gateway: reconciler.Gateway,
				watches: reconciler.watches,
			}
			_, err := lagging.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
			Expect(err).NotTo(HaveOccurred())
			t := getTenant(tenant)
			Expect(t.Status.Phase).To(Equal(tlmv1alpha1.TenantPhaseReady))
			Expect(meta.IsStatusConditionTrue(t.Status.Conditions, tlmv1alpha1.TenantConditionTenantReady)).To(BeTrue())
		})
	})

	Describe("idempotency", func() {
		It("writes nothing on a second reconcile of a Ready tenant", func() {
			alpha := createBlueprint(unique(bpAlpha), routes(exactPath("/alpha")))
			beta := createBlueprint(unique(tierBeta), dependsOn(alpha.Name))
			createTenant(newTenant(tenant, tlmv1alpha1.PlanSubscription))
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, alpha.Name)
			makeReady(widgetGVK, ns, beta.Name)
			acceptIngress(ns, alpha.Name)
			expectPhase(tenant, tlmv1alpha1.TenantPhaseReady)
			time.Sleep(time.Second)

			versions := func() map[string]string {
				out := map[string]string{"tenant": getTenant(tenant).ResourceVersion, "en": getEN(tenant).ResourceVersion}
				for _, o := range []struct {
					key  string
					read func() (*unstructured.Unstructured, error)
				}{
					{bpAlpha, func() (*unstructured.Unstructured, error) { return childOf(widgetGVK, ns, alpha.Name) }},
					{tierBeta, func() (*unstructured.Unstructured, error) { return childOf(widgetGVK, ns, beta.Name) }},
					{"route", func() (*unstructured.Unstructured, error) {
						return childOf(ingress.HTTPRouteGVK, ns, alpha.Name)
					}},
					{"policy", func() (*unstructured.Unstructured, error) {
						return childOf(ingress.BackendTLSPolicyGVK, ns, alpha.Name)
					}},
				} {
					u, err := o.read()
					Expect(err).NotTo(HaveOccurred())
					out[o.key] = u.GetResourceVersion()
				}
				return out
			}
			before := versions()
			conds := getTenant(tenant).Status.Conditions
			for range 2 {
				res, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
				Expect(err).NotTo(HaveOccurred())
				Expect(res).To(Equal(ctrl.Result{RequeueAfter: testResync}), "a settled Tenant comes back on the resync")
			}
			Expect(versions()).To(Equal(before))
			Expect(getTenant(tenant).Status.Conditions).To(Equal(conds))

			By("writing status under the tlm-tenant-operator field manager")
			var statusManagers []string
			for _, mf := range getTenant(tenant).ManagedFields {
				if mf.Subresource == "status" {
					statusManagers = append(statusManagers, mf.Manager)
				}
			}
			Expect(statusManagers).To(ConsistOf(FieldOwner))
		})
	})
})

func setGadgetReady(ns, name, status string) {
	GinkgoHelper()
	Eventually(func() error {
		u, err := childOf(gadgetGVK, ns, name)
		if err != nil {
			return err
		}
		u.Object[keyStatus] = map[string]any{keyConditions: []any{helmCondition("Ready", status)}}
		return k8sClient.Status().Update(ctx, u)
	}, timeout, interval).Should(Succeed())
}
