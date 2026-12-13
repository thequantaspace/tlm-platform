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
	"testing"

	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

func newEN(tenant string, plan tlmv1alpha1.Plan, services ...string) *tlmv1alpha1.ExtendedNamespace {
	en := &tlmv1alpha1.ExtendedNamespace{}
	en.Name = tenant
	en.UID = types.UID("uid-" + tenant)
	en.Spec = tlmv1alpha1.ExtendedNamespaceSpec{TenantName: tenant, Plan: plan, Services: services}
	return en
}

// toUnstructured converts an apply configuration to a generic map for assertions.
func toUnstructured(t *testing.T, ac runtime.ApplyConfiguration) *unstructured.Unstructured {
	t.Helper()
	if u, ok := ac.(interface{ UnstructuredContent() map[string]any }); ok {
		return &unstructured.Unstructured{Object: u.UnstructuredContent()}
	}
	m, err := runtime.DefaultUnstructuredConverter.ToUnstructured(ac)
	if err != nil {
		t.Fatal(err)
	}
	return &unstructured.Unstructured{Object: m}
}

func TestDesiredStateObjectsAndOrder(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree, svcEcho, "web"))
	g.Expect(err).NotTo(HaveOccurred())

	kinds := make([]string, 0, len(objs))
	for _, ac := range objs {
		u := toUnstructured(t, ac)
		kinds = append(kinds, u.GetKind())
		g.Expect(u.GetOwnerReferences()).To(HaveLen(1), "%s/%s", u.GetKind(), u.GetName())
		ref := u.GetOwnerReferences()[0]
		g.Expect(ref.UID).To(Equal(types.UID("uid-acme")))
		g.Expect(*ref.Controller).To(BeTrue())
		g.Expect(*ref.BlockOwnerDeletion).To(BeTrue())
		g.Expect(u.GetLabels()).To(HaveKeyWithValue(labelManagedBy, fieldOwner))
		g.Expect(u.GetLabels()).To(HaveKeyWithValue(labelTenant, "acme"))
	}
	g.Expect(kinds[0]).To(Equal("Namespace"))
	g.Expect(kinds).To(HaveLen(1 + 2*4 + 6 + 3))
}

func TestDesiredStateNamespaceLabels(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanSubscription))
	g.Expect(err).NotTo(HaveOccurred())
	ns := toUnstructured(t, objs[0])
	g.Expect(ns.GetName()).To(Equal("tenant-acme"))
	g.Expect(ns.GetLabels()).To(HaveKeyWithValue(labelPlan, "subscription"))
	g.Expect(ns.GetLabels()).To(HaveKeyWithValue(labelPSAEnforce, "restricted"))
	g.Expect(ns.GetLabels()).To(HaveKeyWithValue(labelPSAEnforceVersion, "v1.37"))
}

func TestDesiredStateRoleHasNoRules(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree, svcEcho))
	g.Expect(err).NotTo(HaveOccurred())
	for _, ac := range objs {
		u := toUnstructured(t, ac)
		if u.GetKind() == "Role" {
			g.Expect(u.Object).NotTo(HaveKey("rules"))
		}
	}
}

func TestCertificateNamesForLongestTenant(t *testing.T) {
	g := NewWithT(t)
	tenant := "a23456789012345678901234567890123456789012345678901234567890"[:56]
	objs, err := desiredState(newEN(tenant, tlmv1alpha1.PlanFree, svcEcho))
	g.Expect(err).NotTo(HaveOccurred())
	var cert *unstructured.Unstructured
	for _, ac := range objs {
		if u := toUnstructured(t, ac); u.GetKind() == "Certificate" {
			cert = u
		}
	}
	g.Expect(cert).NotTo(BeNil())
	g.Expect(cert.GetNamespace()).To(HaveLen(63))
	dns, _, _ := unstructured.NestedStringSlice(cert.Object, "spec", "dnsNames")
	g.Expect(dns).To(Equal([]string{
		svcEcho,
		"echo.tenant-" + tenant + ".svc",
		"echo.tenant-" + tenant + ".svc.cluster.local",
	}))
	_, hasCN, _ := unstructured.NestedString(cert.Object, "spec", "commonName")
	g.Expect(hasCN).To(BeFalse())
}

func TestPlanTableMatchesADR21(t *testing.T) {
	g := NewWithT(t)
	free, sub := planTable[tlmv1alpha1.PlanFree], planTable[tlmv1alpha1.PlanSubscription]

	q := func(s planSizing, name corev1.ResourceName) string {
		v := s.quota[name]
		return v.String()
	}
	g.Expect(q(free, corev1.ResourceRequestsCPU)).To(Equal("1"))
	g.Expect(q(free, corev1.ResourceRequestsMemory)).To(Equal("1536Mi"))
	g.Expect(q(free, corev1.ResourceLimitsCPU)).To(Equal("2"))
	g.Expect(q(free, corev1.ResourceLimitsMemory)).To(Equal("3Gi"))
	g.Expect(q(free, corev1.ResourcePods)).To(Equal("10"))
	g.Expect(q(free, corev1.ResourcePersistentVolumeClaims)).To(Equal("1"))
	g.Expect(q(free, corev1.ResourceRequestsStorage)).To(Equal("2560Mi"))
	g.Expect(q(sub, corev1.ResourceRequestsCPU)).To(Equal("2"))
	g.Expect(q(sub, corev1.ResourceRequestsMemory)).To(Equal("4Gi"))
	g.Expect(q(sub, corev1.ResourceLimitsCPU)).To(Equal("4"))
	g.Expect(q(sub, corev1.ResourceLimitsMemory)).To(Equal("8Gi"))
	g.Expect(q(sub, corev1.ResourcePods)).To(Equal("30"))
	g.Expect(q(sub, corev1.ResourcePersistentVolumeClaims)).To(Equal("3"))
	g.Expect(q(sub, corev1.ResourceRequestsStorage)).To(Equal("10Gi"))
	for _, s := range []planSizing{free, sub} {
		g.Expect(q(s, corev1.ResourceServicesLoadBalancers)).To(Equal("0"))
		g.Expect(q(s, corev1.ResourceServicesNodePorts)).To(Equal("0"))
	}

	str := func(l corev1.ResourceList, n corev1.ResourceName) string { v := l[n]; return v.String() }
	g.Expect(str(free.defaultRequest, corev1.ResourceCPU)).To(Equal("25m"))
	g.Expect(str(free.defaultRequest, corev1.ResourceMemory)).To(Equal("32Mi"))
	g.Expect(str(free.defaultLimit, corev1.ResourceCPU)).To(Equal("250m"))
	g.Expect(str(free.defaultLimit, corev1.ResourceMemory)).To(Equal("128Mi"))
	g.Expect(str(free.max, corev1.ResourceCPU)).To(Equal("500m"))
	g.Expect(str(free.max, corev1.ResourceMemory)).To(Equal("512Mi"))
	g.Expect(str(sub.defaultRequest, corev1.ResourceCPU)).To(Equal("50m"))
	g.Expect(str(sub.defaultRequest, corev1.ResourceMemory)).To(Equal("64Mi"))
	g.Expect(str(sub.defaultLimit, corev1.ResourceCPU)).To(Equal("500m"))
	g.Expect(str(sub.defaultLimit, corev1.ResourceMemory)).To(Equal("256Mi"))
	g.Expect(str(sub.max, corev1.ResourceCPU)).To(Equal("1"))
	g.Expect(str(sub.max, corev1.ResourceMemory)).To(Equal("1Gi"))
}

func TestUnknownPlanIsAnError(t *testing.T) {
	_, err := desiredState(newEN("acme", tlmv1alpha1.Plan("gold")))
	NewWithT(t).Expect(err).To(HaveOccurred())
}

func TestNoNetworkPolicyReachesPKINamespace(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree, svcEcho))
	g.Expect(err).NotTo(HaveOccurred())
	for _, ac := range objs {
		u := toUnstructured(t, ac)
		switch u.GetKind() {
		case "NetworkPolicy":
			np := &networkingv1.NetworkPolicy{}
			g.Expect(runtime.DefaultUnstructuredConverter.FromUnstructured(u.Object, np)).To(Succeed())
			for _, rule := range np.Spec.Egress {
				for _, to := range rule.To {
					g.Expect(to.NamespaceSelector == nil || to.NamespaceSelector.MatchLabels[labelNamespaceName] != "platform-pki").To(BeTrue())
				}
			}
			for _, rule := range np.Spec.Ingress {
				for _, from := range rule.From {
					g.Expect(from.NamespaceSelector == nil || from.NamespaceSelector.MatchLabels[labelNamespaceName] != "platform-pki").To(BeTrue())
				}
			}
		case "Service":
			svc := &corev1.Service{}
			g.Expect(runtime.DefaultUnstructuredConverter.FromUnstructured(u.Object, svc)).To(Succeed())
			g.Expect(svc.Spec.ExternalName).NotTo(ContainSubstring("platform-pki"))
		}
	}
}
