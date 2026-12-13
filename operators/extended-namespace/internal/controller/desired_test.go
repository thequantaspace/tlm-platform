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
	"net/netip"
	"testing"

	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	discoveryv1 "k8s.io/api/discovery/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	addrOne = "10.0.0.1"
	addrTwo = "10.0.0.2"

	egressPolicy = "allow-egress-kube-apiserver-cnpg"
)

var testAPI = apiServerEndpoints{netip.MustParseAddrPort("172.18.0.2:6443")}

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
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree, svcEcho, "web"), testAPI)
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
	g.Expect(kinds).To(HaveLen(1 + 2*4 + 8 + 3))
}

func TestDesiredStateNamespaceLabels(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanSubscription), testAPI)
	g.Expect(err).NotTo(HaveOccurred())
	ns := toUnstructured(t, objs[0])
	g.Expect(ns.GetName()).To(Equal("tenant-acme"))
	g.Expect(ns.GetLabels()).To(HaveKeyWithValue(labelPlan, "subscription"))
	g.Expect(ns.GetLabels()).To(HaveKeyWithValue(labelPSAEnforce, "restricted"))
	g.Expect(ns.GetLabels()).To(HaveKeyWithValue(labelPSAEnforceVersion, "v1.37"))
}

func TestDesiredStateRoleHasNoRules(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree, svcEcho), testAPI)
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
	objs, err := desiredState(newEN(tenant, tlmv1alpha1.PlanFree, svcEcho), testAPI)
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

func TestPlanTableMatchesADR21And29(t *testing.T) {
	g := NewWithT(t)
	free, sub := planTable[tlmv1alpha1.PlanFree], planTable[tlmv1alpha1.PlanSubscription]

	q := func(s planSizing, name corev1.ResourceName) string {
		v := s.quota[name]
		return v.String()
	}
	g.Expect(q(free, corev1.ResourceRequestsCPU)).To(Equal("1"))
	g.Expect(q(free, corev1.ResourceRequestsMemory)).To(Equal("1536Mi"))
	g.Expect(q(free, corev1.ResourceLimitsCPU)).To(Equal("3"))
	g.Expect(q(free, corev1.ResourceLimitsMemory)).To(Equal("3Gi"))
	g.Expect(q(free, corev1.ResourcePods)).To(Equal("16"))
	g.Expect(q(free, corev1.ResourcePersistentVolumeClaims)).To(Equal("1"))
	g.Expect(q(free, corev1.ResourceRequestsStorage)).To(Equal("2560Mi"))
	g.Expect(q(sub, corev1.ResourceRequestsCPU)).To(Equal("2"))
	g.Expect(q(sub, corev1.ResourceRequestsMemory)).To(Equal("4Gi"))
	g.Expect(q(sub, corev1.ResourceLimitsCPU)).To(Equal("6"))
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
	_, err := desiredState(newEN("acme", tlmv1alpha1.Plan("gold")), testAPI)
	NewWithT(t).Expect(err).To(HaveOccurred())
}

func TestNoNetworkPolicyReachesPKINamespace(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree, svcEcho), testAPI)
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

func policyNamed(t *testing.T, objs []runtime.ApplyConfiguration, name string) *networkingv1.NetworkPolicy {
	t.Helper()
	for _, ac := range objs {
		u := toUnstructured(t, ac)
		if u.GetKind() == "NetworkPolicy" && u.GetName() == name {
			np := &networkingv1.NetworkPolicy{}
			NewWithT(t).Expect(runtime.DefaultUnstructuredConverter.FromUnstructured(u.Object, np)).To(Succeed())
			return np
		}
	}
	t.Fatalf("no NetworkPolicy %s", name)
	return nil
}

func TestCNPGIngressPolicy(t *testing.T) {
	g := NewWithT(t)
	objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree), testAPI)
	g.Expect(err).NotTo(HaveOccurred())
	np := policyNamed(t, objs, "allow-from-cnpg-operator")

	g.Expect(np.Spec.PodSelector.MatchLabels).To(BeEmpty())
	g.Expect(np.Spec.PodSelector.MatchExpressions).To(ConsistOf(
		metav1.LabelSelectorRequirement{Key: "cnpg.io/cluster", Operator: metav1.LabelSelectorOpExists}))
	g.Expect(np.Spec.PolicyTypes).To(ConsistOf(networkingv1.PolicyTypeIngress))
	g.Expect(np.Spec.Egress).To(BeEmpty())
	g.Expect(np.Spec.Ingress).To(HaveLen(1))
	rule := np.Spec.Ingress[0]
	g.Expect(rule.From).To(HaveLen(1))
	g.Expect(rule.From[0].NamespaceSelector.MatchLabels).To(Equal(map[string]string{"kubernetes.io/metadata.name": "cnpg-system"}))
	g.Expect(rule.From[0].PodSelector.MatchLabels).To(Equal(map[string]string{"app.kubernetes.io/name": "cloudnative-pg"}))
	g.Expect(rule.Ports).To(HaveLen(2))
	for i, want := range []int32{8000, 5432} {
		g.Expect(*rule.Ports[i].Protocol).To(Equal(corev1.ProtocolTCP))
		g.Expect(rule.Ports[i].Port.IntVal).To(Equal(want))
	}
}

func egressTargets(np *networkingv1.NetworkPolicy) []string {
	var out []string
	for _, rule := range np.Spec.Egress {
		for _, to := range rule.To {
			for _, p := range rule.Ports {
				out = append(out, to.IPBlock.CIDR+":"+p.Port.String())
			}
		}
	}
	return out
}

func TestCNPGEgressPolicyFollowsAPIServerEndpoints(t *testing.T) {
	cases := map[string]struct {
		api  apiServerEndpoints
		want []string
	}{
		"one IPv4 endpoint": {
			api:  apiServerEndpoints{netip.MustParseAddrPort("172.18.0.2:6443")},
			want: []string{"172.18.0.2/32:6443"},
		},
		"two endpoints, in the order given": {
			api:  apiServerEndpoints{netip.MustParseAddrPort("10.0.0.1:6443"), netip.MustParseAddrPort("10.0.0.2:6443")},
			want: []string{"10.0.0.1/32:6443", "10.0.0.2/32:6443"},
		},
		"IPv6 endpoint": {
			api:  apiServerEndpoints{netip.MustParseAddrPort("[fd00::2]:6443")},
			want: []string{"fd00::2/128:6443"},
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			g := NewWithT(t)
			objs, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree), tc.api)
			g.Expect(err).NotTo(HaveOccurred())
			np := policyNamed(t, objs, egressPolicy)
			g.Expect(np.Spec.PodSelector.MatchExpressions).To(ConsistOf(
				metav1.LabelSelectorRequirement{Key: "cnpg.io/cluster", Operator: metav1.LabelSelectorOpExists}))
			g.Expect(np.Spec.PolicyTypes).To(ConsistOf(networkingv1.PolicyTypeEgress))
			g.Expect(np.Spec.Ingress).To(BeEmpty())
			g.Expect(egressTargets(np)).To(Equal(tc.want))
		})
	}
}

func TestDesiredStateWithoutAPIServerEndpointsIsAnError(t *testing.T) {
	_, err := desiredState(newEN("acme", tlmv1alpha1.PlanFree), nil)
	NewWithT(t).Expect(err).To(MatchError(errNoAPIServerEndpoints))
}

func httpsSlice(endpoints ...discoveryv1.Endpoint) *discoveryv1.EndpointSlice {
	return &discoveryv1.EndpointSlice{
		Ports:     []discoveryv1.EndpointPort{{Name: new("https"), Port: new(int32(6443))}},
		Endpoints: endpoints,
	}
}

func TestAPIServerEndpointsFrom(t *testing.T) {
	notReady := discoveryv1.EndpointConditions{Ready: new(false)}
	ready := discoveryv1.EndpointConditions{Ready: new(true)}

	t.Run("sorts, deduplicates and unmaps", func(t *testing.T) {
		g := NewWithT(t)
		got, err := apiServerEndpointsFrom(httpsSlice(
			discoveryv1.Endpoint{Addresses: []string{"10.0.0.9", addrTwo}, Conditions: ready},
			discoveryv1.Endpoint{Addresses: []string{addrTwo, "::ffff:10.0.0.1"}},
		))
		g.Expect(err).NotTo(HaveOccurred())
		g.Expect(got).To(Equal(apiServerEndpoints{
			netip.MustParseAddrPort("10.0.0.1:6443"), netip.MustParseAddrPort("10.0.0.2:6443"), netip.MustParseAddrPort("10.0.0.9:6443"),
		}))
	})
	t.Run("skips endpoints that are not ready", func(t *testing.T) {
		g := NewWithT(t)
		got, err := apiServerEndpointsFrom(httpsSlice(
			discoveryv1.Endpoint{Addresses: []string{addrOne}, Conditions: notReady},
			discoveryv1.Endpoint{Addresses: []string{addrTwo}},
		))
		g.Expect(err).NotTo(HaveOccurred())
		g.Expect(got).To(Equal(apiServerEndpoints{netip.MustParseAddrPort("10.0.0.2:6443")}))
	})
	t.Run("errors when no endpoint is ready", func(t *testing.T) {
		_, err := apiServerEndpointsFrom(httpsSlice(discoveryv1.Endpoint{Addresses: []string{addrOne}, Conditions: notReady}))
		NewWithT(t).Expect(err).To(MatchError(errNoAPIServerEndpoints))
	})
	t.Run("errors when the slice has no endpoints", func(t *testing.T) {
		_, err := apiServerEndpointsFrom(httpsSlice())
		NewWithT(t).Expect(err).To(MatchError(errNoAPIServerEndpoints))
	})
	t.Run("errors when there is no port named https", func(t *testing.T) {
		s := httpsSlice(discoveryv1.Endpoint{Addresses: []string{addrOne}})
		s.Ports[0].Name = new("metrics")
		_, err := apiServerEndpointsFrom(s)
		NewWithT(t).Expect(err).To(MatchError(errNoAPIServerEndpoints))
	})
	t.Run("errors on an address that does not parse", func(t *testing.T) {
		_, err := apiServerEndpointsFrom(httpsSlice(discoveryv1.Endpoint{Addresses: []string{"not-an-ip"}}))
		NewWithT(t).Expect(err).To(HaveOccurred())
		NewWithT(t).Expect(err).NotTo(MatchError(errNoAPIServerEndpoints))
	})
}
