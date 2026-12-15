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
	"strconv"
	"testing"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

const (
	// caseLabel scopes this file's blueprints to one Tenant, because the catalog is shared by all specs.
	caseLabel  = "onboarding.example.test/case"
	touchLabel = "onboarding.example.test/touch"
	signingKey = "SIGNING_KEY"
	// generatedValue is base64url without padding of 32 random bytes.
	generatedValue = `^[A-Za-z0-9_-]{43}$`
	quiet          = 2 * time.Second
	// testResync stands in for DefaultResync, so a spec can wait for the periodic pass.
	testResync = 5 * time.Second
)

// onlyFor applies the blueprint to the Tenant labeled caseLabel=tenant, and to no other spec's Tenant.
func onlyFor(tenant string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchLabels: map[string]string{caseLabel: tenant}}
	}
}

// generates declares a generated Secret with the key signingKey.
func generates(name string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.GeneratedSecrets = append(bp.Spec.GeneratedSecrets, tlmv1alpha1.GeneratedSecret{Name: name, Key: signingKey})
	}
}

func mailEgress() bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.PlatformEgress = []tlmv1alpha1.PlatformEndpoint{tlmv1alpha1.PlatformEndpointMail}
	}
}

func onboarding(o tlmv1alpha1.Onboarding) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.Onboarding = &o }
}

// caseTenant creates a free Tenant carrying the label that onlyFor selects.
func caseTenant(tenant string) *tlmv1alpha1.Tenant {
	GinkgoHelper()
	t := newTenant(tenant, tlmv1alpha1.PlanFree)
	t.Labels = map[string]string{caseLabel: tenant}
	createTenant(t)
	return getTenant(tenant)
}

// touchTenant changes a label, which the controller watches, to force a reconcile.
func touchTenant(tenant string) {
	GinkgoHelper()
	updateTenant(tenant, func(t *tlmv1alpha1.Tenant) {
		t.Labels[touchLabel] = strconv.FormatInt(time.Now().UnixNano(), 10)
	})
}

func getSecret(ns, name string) (*corev1.Secret, error) {
	s := &corev1.Secret{}
	return s, k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: name}, s)
}

func waitSecret(ns, name string) *corev1.Secret {
	GinkgoHelper()
	var s *corev1.Secret
	Eventually(func() error {
		var err error
		s, err = getSecret(ns, name)
		return err
	}, timeout, interval).Should(Succeed())
	return s
}

func secretGone(ns, name string) bool {
	_, err := getSecret(ns, name)
	return apierrors.IsNotFound(err)
}

// createNamespace creates tenant-<t> ahead of the controller, so a test can put objects in it.
func createNamespace(ns string) {
	GinkgoHelper()
	Expect(client.IgnoreAlreadyExists(k8sClient.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}}))).To(Succeed())
}

// expectGenerated asserts the shape of a generated Secret and returns its value.
func expectGenerated(s *corev1.Secret, t *tlmv1alpha1.Tenant, bp string) string {
	GinkgoHelper()
	Expect(s.Type).To(Equal(corev1.SecretTypeOpaque))
	Expect(s.Labels).To(HaveKeyWithValue(labelManagedBy, FieldOwner))
	Expect(s.Labels).To(HaveKeyWithValue(labelTenant, t.Name))
	Expect(s.Labels).To(HaveKeyWithValue(LabelGeneratedFor, bp))
	expectControlledBy(s, t)
	Expect(s.Data).To(HaveLen(1))
	Expect(s.Data).To(HaveKey(signingKey))
	value := string(s.Data[signingKey])
	Expect(value).To(MatchRegexp(generatedValue))
	return value
}

func TestResyncDefault(t *testing.T) {
	for _, tc := range []struct {
		set, want time.Duration
	}{{0, DefaultResync}, {-time.Second, DefaultResync}, {time.Minute, time.Minute}} {
		if got := (&Reconciler{Resync: tc.set}).resync(); got != tc.want {
			t.Errorf("Resync %v: got %v, want %v", tc.set, got, tc.want)
		}
	}
	if DefaultResync != 5*time.Minute {
		t.Errorf("DefaultResync is %v; the AC 8 e2e waits up to 6 minutes for it", DefaultResync)
	}
}

var _ = Describe("Onboarding fields in the tenant controller (milestone 8)", func() {
	var (
		tenant string
		ns     string
	)
	BeforeEach(func() {
		tenant = unique("onb")
		ns = tenantNamespace(tenant)
	})

	Describe("generated Secrets", func() {
		It("creates the Secret before the child CR, and neither while the namespace isn't ready", func() {
			bp := createBlueprint(unique("widget"), onlyFor(tenant), generates("signing-key"))
			t := caseTenant(tenant)

			By("writing neither while the namespace isn't ready")
			setNamespaceReady(tenant, false, tlmv1alpha1.ExtendedNamespaceReasonNamespaceNotReady, "namespace is not Active")
			expectCond(tenant, tlmv1alpha1.TenantConditionNamespaceReady, metav1.ConditionFalse, rollup.ReasonNamespaceProvisioning)
			Consistently(func() bool {
				return secretGone(ns, "signing-key") && childGone(widgetGVK, ns, bp.Name)
			}, quiet, interval).Should(BeTrue())

			By("creating the Secret, then the child, once it is ready")
			namespaceReady(tenant)
			child := waitChild(widgetGVK, ns, bp.Name)
			s, err := getSecret(ns, "signing-key")
			Expect(err).NotTo(HaveOccurred(), "the child exists but its generated Secret doesn't")
			Expect(s.CreationTimestamp.Time).NotTo(BeTemporally(">", child.GetCreationTimestamp().Time))
			expectGenerated(s, t, bp.Name)
		})

		It("keeps the Secret across reconciles, and the resync recreates it with a new value after a delete", func() {
			bp := createBlueprint(unique("widget"), onlyFor(tenant), generates("signing-key"))
			t := caseTenant(tenant)
			namespaceReady(tenant)
			waitChild(widgetGVK, ns, bp.Name)
			first := waitSecret(ns, "signing-key")
			value := expectGenerated(first, t, bp.Name)

			By("leaving it alone on later reconciles")
			for range 3 {
				touchTenant(tenant)
			}
			Consistently(func(g Gomega) {
				s, err := getSecret(ns, "signing-key")
				g.Expect(err).NotTo(HaveOccurred())
				g.Expect(s.UID).To(Equal(first.UID))
				g.Expect(s.ResourceVersion).To(Equal(first.ResourceVersion))
				g.Expect(string(s.Data[signingKey])).To(Equal(value))
			}, quiet, interval).Should(Succeed())

			By("recreating it on the resync pass after a delete, with no other event")
			Expect(k8sClient.Delete(ctx, first)).To(Succeed())
			var again *corev1.Secret
			Eventually(func(g Gomega) {
				var err error
				again, err = getSecret(ns, "signing-key")
				g.Expect(err).NotTo(HaveOccurred())
				g.Expect(again.UID).NotTo(Equal(first.UID))
			}, timeout, interval).Should(Succeed())
			Expect(expectGenerated(again, t, bp.Name)).NotTo(Equal(value))
		})

		It("patches a missing key into a Secret it controls and leaves the other keys alone", func() {
			bp := createBlueprint(unique("widget"), onlyFor(tenant), generates("signing-key"))
			t := caseTenant(tenant)
			namespaceReady(tenant)
			s := waitSecret(ns, "signing-key")
			expectGenerated(s, t, bp.Name)

			s.Data = map[string][]byte{"OTHER": []byte("keep")}
			Expect(k8sClient.Update(ctx, s)).To(Succeed())
			touchTenant(tenant)

			Eventually(func(g Gomega) {
				got, err := getSecret(ns, "signing-key")
				g.Expect(err).NotTo(HaveOccurred())
				g.Expect(got.UID).To(Equal(s.UID))
				g.Expect(got.Data).To(HaveLen(2))
				g.Expect(got.Data).To(HaveKeyWithValue("OTHER", []byte("keep")))
				g.Expect(string(got.Data[signingKey])).To(MatchRegexp(generatedValue))
			}, timeout, interval).Should(Succeed())
		})

		It("reports SecretConflict for a Secret it doesn't control, and holds the child back", func() {
			createNamespace(ns)
			foreign := &corev1.Secret{
				ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: "signing-key"},
				Data:       map[string][]byte{signingKey: []byte("someone-else")},
			}
			Expect(k8sClient.Create(ctx, foreign)).To(Succeed())
			bp := createBlueprint(unique("widget"), onlyFor(tenant), generates("signing-key"))
			caseTenant(tenant)
			namespaceReady(tenant)

			c := expectCond(tenant, svcCond(bp.Name), metav1.ConditionFalse, rollup.ReasonSecretConflict)
			Expect(c.Message).To(ContainSubstring("signing-key"))
			Expect(c.Message).NotTo(ContainSubstring("someone-else"))
			Consistently(func() bool { return childGone(widgetGVK, ns, bp.Name) }, quiet, interval).Should(BeTrue())

			got, err := getSecret(ns, "signing-key")
			Expect(err).NotTo(HaveOccurred())
			Expect(got.ResourceVersion).To(Equal(foreign.ResourceVersion))
			Expect(got.Data).To(Equal(foreign.Data))
			Expect(metav1.GetControllerOf(got)).To(BeNil())
		})

		It("gives the Secret to the first blueprint by name when two declare it", func() {
			first := createBlueprint(unique("gadget"), onlyFor(tenant), generates("shared-key"))
			second := createBlueprint(first.Name+"-later", onlyFor(tenant), generates("shared-key"))
			t := caseTenant(tenant)
			servicesChanged(tenant, first.Name, second.Name)

			c := expectCond(tenant, svcCond(second.Name), metav1.ConditionFalse, rollup.ReasonSecretConflict)
			Expect(c.Message).To(ContainSubstring("shared-key"))
			Expect(c.Message).To(ContainSubstring(first.Name))
			waitChild(widgetGVK, ns, first.Name)
			expectGenerated(waitSecret(ns, "shared-key"), t, first.Name)
			Consistently(func() bool { return childGone(widgetGVK, ns, second.Name) }, quiet, interval).Should(BeTrue())
		})

		It("creates the Secret for a child that already exists, without changing the child", func() {
			bp := createBlueprint(unique("widget"), onlyFor(tenant))
			t := caseTenant(tenant)
			namespaceReady(tenant)
			child := waitChild(widgetGVK, ns, bp.Name)
			Consistently(func() bool { return secretGone(ns, "signing-key") }, time.Second, interval).Should(BeTrue())

			updateBlueprint(bp.Name, generates("signing-key"))
			expectGenerated(waitSecret(ns, "signing-key"), t, bp.Name)
			Expect(waitChild(widgetGVK, ns, bp.Name).GetGeneration()).To(Equal(child.GetGeneration()))
		})

		It("creates the Secret for an existing child that waits for a dependency", func() {
			dep := createBlueprint(unique("gadget"), onlyFor(tenant))
			bp := createBlueprint(unique("widget"), onlyFor(tenant), dependsOn(dep.Name))
			t := caseTenant(tenant)
			namespaceReady(tenant)
			makeReady(widgetGVK, ns, dep.Name)
			child := waitChild(widgetGVK, ns, bp.Name)

			By("making the dependency unready, so the child waits")
			setChildStatus(widgetGVK, ns, dep.Name, []any{helmCondition(condDeployed, statusFalse)}, "Deployment/"+dep.Name)
			// A waiting child that exists reports its own readiness, so the dependency's condition is the signal.
			Eventually(func() metav1.ConditionStatus {
				if c := condOf(tenant, svcCond(dep.Name)); c != nil {
					return c.Status
				}
				return ""
			}, timeout, interval).Should(Equal(metav1.ConditionFalse))

			updateBlueprint(bp.Name, generates("signing-key"))
			expectGenerated(waitSecret(ns, "signing-key"), t, bp.Name)
			Expect(waitChild(widgetGVK, ns, bp.Name).GetGeneration()).To(Equal(child.GetGeneration()))
		})
	})

	Describe("ExtendedNamespace mailEgress and operatorAccess", func() {
		It("writes both from the blueprints, sorted and deduplicated, and removes them when the blueprints drop the fields", func() {
			// widget is created first but sorts after gadget.
			widget := createBlueprint(unique("widget"), onlyFor(tenant), mailEgress(), routes(exactPath("/start")),
				onboarding(tlmv1alpha1.Onboarding{
					ProvisionAdmin: &tlmv1alpha1.ProvisionAdminHook{
						Hook: tlmv1alpha1.Hook{Path: "/hook/provision", ServicePort: 9443}, SetupPath: "/start",
					},
					AdminStatus: &tlmv1alpha1.Hook{Path: "/hook/status", ServicePort: 8443},
				}))
			gadget := createBlueprint(unique("gadget"), onlyFor(tenant), mailEgress(),
				onboarding(tlmv1alpha1.Onboarding{InviteAdmin: &tlmv1alpha1.Hook{Path: "/hook/invite", ServicePort: 7443}}))
			plain := createBlueprint(unique("plain"), onlyFor(tenant))
			caseTenant(tenant)

			By("writing both lists")
			Eventually(func(g Gomega) {
				en := getEN(tenant)
				g.Expect(en.Spec.Services).To(ConsistOf(widget.Name, gadget.Name, plain.Name))
				g.Expect(en.Spec.MailEgress).To(Equal([]string{gadget.Name, widget.Name}))
				g.Expect(en.Spec.OperatorAccess).To(Equal([]tlmv1alpha1.ServicePorts{
					{Service: gadget.Name, Ports: []int32{7443}},
					{Service: widget.Name, Ports: []int32{8443, 9443}},
				}))
			}, timeout, interval).Should(Succeed())

			By("deduplicating a port that two hooks share")
			updateBlueprint(widget.Name, func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Onboarding.InviteAdmin = &tlmv1alpha1.Hook{Path: "/hook/invite", ServicePort: 8443}
				bp.Spec.Onboarding.AdminStatus = &tlmv1alpha1.Hook{Path: "/hook/status", ServicePort: 9443}
			})
			updateBlueprint(gadget.Name, func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.Onboarding = nil })
			Eventually(func(g Gomega) {
				g.Expect(getEN(tenant).Spec.OperatorAccess).To(Equal([]tlmv1alpha1.ServicePorts{
					{Service: widget.Name, Ports: []int32{8443, 9443}},
				}))
			}, timeout, interval).Should(Succeed())

			By("removing both when no blueprint declares them")
			for _, name := range []string{widget.Name, gadget.Name} {
				updateBlueprint(name, func(bp *tlmv1alpha1.ServiceBlueprint) {
					bp.Spec.PlatformEgress = nil
					bp.Spec.Onboarding = nil
				})
			}
			Eventually(func(g Gomega) {
				en := &unstructured.Unstructured{}
				en.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("ExtendedNamespace"))
				g.Expect(k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, en)).To(Succeed())
				spec, _, _ := unstructured.NestedMap(en.Object, "spec")
				g.Expect(spec).NotTo(HaveKey("mailEgress"))
				g.Expect(spec).NotTo(HaveKey("operatorAccess"))
				g.Expect(spec).To(HaveKey("services"))
			}, timeout, interval).Should(Succeed())
		})
	})
})
