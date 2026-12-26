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
	"strings"
	"sync/atomic"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	discoveryv1 "k8s.io/api/discovery/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/util/retry"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	svcEcho   = "echo"
	svcAPI    = "api"
	svcWeb    = "web"
	statusKey = "status"
	timeout   = 20 * time.Second
	interval  = 100 * time.Millisecond
)

var tenantCounter atomic.Int32

// uniqueTenant gives every case its own tenant, so cases never share a namespace.
func uniqueTenant() string { return fmt.Sprintf("case%d", tenantCounter.Add(1)) }

func create(tenant string, plan tlmv1alpha1.Plan, services ...string) *tlmv1alpha1.ExtendedNamespace {
	GinkgoHelper()
	en := newEN(tenant, plan, services...)
	en.UID = ""
	Expect(k8sClient.Create(ctx, en)).To(Succeed())
	DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, en))).To(Succeed()) })
	return en
}

func fetch(name string) *tlmv1alpha1.ExtendedNamespace {
	GinkgoHelper()
	en := &tlmv1alpha1.ExtendedNamespace{}
	Expect(k8sClient.Get(ctx, types.NamespacedName{Name: name}, en)).To(Succeed())
	return en
}

// updateEN applies change to a fresh copy of the ExtendedNamespace and retries on a conflict,
// since the controller writes the same object (its finalizer and status) while we change it.
func updateEN(name string, change func(*tlmv1alpha1.ExtendedNamespace)) {
	GinkgoHelper()
	Expect(retry.RetryOnConflict(retry.DefaultRetry, func() error {
		en := &tlmv1alpha1.ExtendedNamespace{}
		if err := k8sClient.Get(ctx, types.NamespacedName{Name: name}, en); err != nil {
			return err
		}
		change(en)
		return k8sClient.Update(ctx, en)
	})).To(Succeed())
}

func readyOf(name string) *metav1.Condition {
	en := &tlmv1alpha1.ExtendedNamespace{}
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: name}, en); err != nil {
		return nil
	}
	return meta.FindStatusCondition(en.Status.Conditions, tlmv1alpha1.ExtendedNamespaceConditionReady)
}

func expectReason(name string, status metav1.ConditionStatus, reason string) {
	GinkgoHelper()
	Eventually(func() string {
		c := readyOf(name)
		if c == nil || c.Status != status {
			return ""
		}
		return c.Reason
	}, timeout, interval).Should(Equal(reason))
}

func certOf(ns, name string) *unstructured.Unstructured {
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(certificateGVK)
	u.SetNamespace(ns)
	u.SetName(name)
	return u
}

func getCert(ns, name string) (*unstructured.Unstructured, error) {
	u := certOf(ns, name)
	return u, k8sClient.Get(ctx, client.ObjectKeyFromObject(u), u)
}

func markCertificate(ns, name string, status string) {
	GinkgoHelper()
	Eventually(func(g Gomega) {
		u, err := getCert(ns, name)
		g.Expect(err).NotTo(HaveOccurred())
		g.Expect(unstructured.SetNestedSlice(u.Object, []any{map[string]any{
			"type":               "Ready",
			statusKey:            status,
			"observedGeneration": u.GetGeneration(),
			"reason":             "Test",
			"lastTransitionTime": metav1.Now().UTC().Format(time.RFC3339),
		}}, statusKey, "conditions")).To(Succeed())
		g.Expect(k8sClient.Status().Update(ctx, u)).To(Succeed())
	}, timeout, interval).Should(Succeed())
}

func exists(obj client.Object) bool {
	err := k8sClient.Get(ctx, client.ObjectKeyFromObject(obj), obj)
	if err == nil {
		return true
	}
	Expect(apierrors.IsNotFound(err)).To(BeTrue(), "unexpected error: %v", err)
	return false
}

// namespacedChildren returns every operator-created object in ns, with its owner references.
func namespacedChildren(ns string) []client.Object {
	GinkgoHelper()
	var out []client.Object
	inNS := client.InNamespace(ns)
	collect := func(list client.ObjectList) {
		Expect(k8sClient.List(ctx, list, inNS)).To(Succeed())
		items, err := meta.ExtractList(list)
		Expect(err).NotTo(HaveOccurred())
		for _, it := range items {
			obj := it.(client.Object)
			// The API server publishes a ConfigMap and ServiceAccount of its own in every namespace.
			if obj.GetName() == "kube-root-ca.crt" || (obj.GetName() == "default" && obj.GetLabels()[labelManagedBy] == "") {
				continue
			}
			out = append(out, obj)
		}
	}
	collect(&corev1.ServiceAccountList{})
	collect(&rbacv1.RoleList{})
	collect(&rbacv1.RoleBindingList{})
	collect(&networkingv1.NetworkPolicyList{})
	collect(&corev1.ServiceList{})
	collect(&corev1.ResourceQuotaList{})
	collect(&corev1.LimitRangeList{})
	collect(certificateList())
	return out
}

func resourceVersions(ns string) map[string]string {
	GinkgoHelper()
	out := map[string]string{}
	for _, o := range namespacedChildren(ns) {
		out[fmt.Sprintf("%T/%s", o, o.GetName())] = o.GetResourceVersion()
	}
	return out
}

func apiServerSlice() *discoveryv1.EndpointSlice {
	GinkgoHelper()
	s := &discoveryv1.EndpointSlice{}
	Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: apiServerSliceNamespace, Name: apiServerSliceName}, s)).To(Succeed())
	return s
}

// restoreSlice returns orig with the live resourceVersion, so an Update puts the original addresses back.
func restoreSlice(orig *discoveryv1.EndpointSlice) *discoveryv1.EndpointSlice {
	GinkgoHelper()
	s := orig.DeepCopy()
	s.ResourceVersion = apiServerSlice().ResourceVersion
	return s
}

// apiServerCIDRs is what the egress policy must list for the slice as it stands now.
func apiServerCIDRs() []string {
	GinkgoHelper()
	eps, err := apiServerEndpointsFrom(apiServerSlice())
	Expect(err).NotTo(HaveOccurred())
	out := make([]string, 0, len(eps))
	for _, ep := range eps {
		out = append(out, fmt.Sprintf("%s/%d:%d", ep.Addr(), ep.Addr().BitLen(), ep.Port()))
	}
	return out
}

// portsOf renders policy ports as protocol/port, in order.
func portsOf(ports []networkingv1.NetworkPolicyPort) []string {
	out := make([]string, 0, len(ports))
	for _, p := range ports {
		out = append(out, fmt.Sprintf("%s/%s", *p.Protocol, p.Port.String()))
	}
	return out
}

func qty(l corev1.ResourceList, n corev1.ResourceName) string {
	v := l[n]
	return v.String()
}

var _ = Describe("ExtendedNamespace controller", func() {
	Describe("create", func() {
		It("creates the namespace and every prerequisite, and waits for certificates", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			en := create(tenant, tlmv1alpha1.PlanFree, svcEcho, svcWeb)

			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)
			Expect(readyOf(tenant).Message).To(Equal("certificates not ready: echo, web"))

			namespace := &corev1.Namespace{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespace)).To(Succeed())
			Expect(namespace.Labels).To(HaveKeyWithValue(labelTenant, tenant))
			Expect(namespace.Labels).To(HaveKeyWithValue(labelPlan, "free"))
			Expect(namespace.Labels).To(HaveKeyWithValue(labelPSAEnforce, "restricted"))
			Expect(namespace.Labels).To(HaveKeyWithValue(labelPSAEnforceVersion, "v1.37"))

			for _, svc := range []string{svcEcho, svcWeb} {
				Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: svc}, &corev1.ServiceAccount{})).To(Succeed())

				role := &rbacv1.Role{}
				Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: svc}, role)).To(Succeed())
				Expect(role.Rules).To(BeEmpty())

				rb := &rbacv1.RoleBinding{}
				Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: svc}, rb)).To(Succeed())
				Expect(rb.RoleRef).To(Equal(rbacv1.RoleRef{APIGroup: "rbac.authorization.k8s.io", Kind: "Role", Name: svc}))
				Expect(rb.Subjects).To(ConsistOf(rbacv1.Subject{Kind: rbacv1.ServiceAccountKind, Name: svc, Namespace: ns}))

				c, err := getCert(ns, svc)
				Expect(err).NotTo(HaveOccurred())
				spec, _, _ := unstructured.NestedMap(c.Object, "spec")
				Expect(spec).To(HaveKeyWithValue("secretName", svc+"-tls"))
				Expect(spec).To(HaveKeyWithValue("dnsNames", ConsistOf(svc, svc+"."+ns+".svc", svc+"."+ns+".svc.cluster.local")))
				Expect(spec).To(HaveKeyWithValue("duration", "2160h"))
				Expect(spec).To(HaveKeyWithValue("renewBefore", "720h"))
				Expect(spec).To(HaveKeyWithValue("usages", ConsistOf("digital signature", "server auth", "client auth")))
				Expect(spec).To(HaveKeyWithValue("privateKey", And(
					HaveKeyWithValue("algorithm", "ECDSA"),
					HaveKeyWithValue("size", BeEquivalentTo(256)),
					HaveKeyWithValue("rotationPolicy", "Always"),
				)))
				Expect(spec).To(HaveKeyWithValue("issuerRef", And(
					HaveKeyWithValue("group", "cert-manager.io"),
					HaveKeyWithValue("kind", "ClusterIssuer"),
					HaveKeyWithValue("name", "platform-ca"),
				)))
				Expect(spec).To(HaveKeyWithValue("secretTemplate", HaveKeyWithValue("labels",
					And(HaveKeyWithValue(labelService, svc), HaveKeyWithValue(labelTenant, tenant), HaveKeyWithValue(labelManagedBy, fieldOwner)))))
				Expect(spec).NotTo(HaveKey("commonName"))
				Expect(c.GetLabels()).To(HaveKeyWithValue(labelService, svc))
			}

			nps := &networkingv1.NetworkPolicyList{}
			Expect(k8sClient.List(ctx, nps, client.InNamespace(ns))).To(Succeed())
			names := make([]string, 0, len(nps.Items))
			for _, np := range nps.Items {
				names = append(names, np.Name)
			}
			Expect(names).To(ConsistOf("default-deny", "allow-same-namespace", "allow-from-envoy-gateway",
				"allow-from-prometheus", "allow-egress-otel-collector", "allow-egress-dns",
				"allow-from-cnpg-operator", egressPolicy))

			egress := &networkingv1.NetworkPolicy{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: egressPolicy}, egress)).To(Succeed())
			Expect(egressTargets(egress)).To(Equal(apiServerCIDRs()))

			otel := &corev1.Service{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: "otel-collector"}, otel)).To(Succeed())
			Expect(otel.Spec.Type).To(Equal(corev1.ServiceTypeExternalName))
			Expect(otel.Spec.ExternalName).To(Equal("otel-collector.platform-observability.svc.cluster.local"))

			quota := &corev1.ResourceQuota{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: "tenant-quota"}, quota)).To(Succeed())
			Expect(qty(quota.Spec.Hard, corev1.ResourceRequestsMemory)).To(Equal("1536Mi"))
			Expect(qty(quota.Spec.Hard, corev1.ResourcePods)).To(Equal("16"))
			Expect(qty(quota.Spec.Hard, corev1.ResourceLimitsCPU)).To(Equal("3"))
			lr := &corev1.LimitRange{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: "tenant-limits"}, lr)).To(Succeed())
			Expect(lr.Spec.Limits).To(HaveLen(1))
			Expect(lr.Spec.Limits[0].Type).To(Equal(corev1.LimitTypeContainer))
			Expect(qty(lr.Spec.Limits[0].Default, corev1.ResourceMemory)).To(Equal("128Mi"))

			By("owning every child through a controller reference to the ExtendedNamespace")
			stored := fetch(tenant)
			owned := append(namespacedChildren(ns), namespace)
			Expect(owned).NotTo(BeEmpty())
			for _, o := range owned {
				Expect(metav1.IsControlledBy(o, stored)).To(BeTrue(), "%T %s", o, o.GetName())
				ref := metav1.GetControllerOf(o)
				Expect(ref.UID).To(Equal(en.UID))
				Expect(ref.BlockOwnerDeletion).To(HaveValue(BeTrue()))
			}
		})

		It("accepts the longest tenant name", func() {
			tenant := "t" + strings.Repeat("x", 55)
			create(tenant, tlmv1alpha1.PlanFree)
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)
			Expect(k8sClient.Get(ctx, types.NamespacedName{Name: "tenant-" + tenant}, &corev1.Namespace{})).To(Succeed())
		})
	})

	Describe("dependency state", func() {
		It("becomes Ready when every certificate is Ready, and follows a certificate going back", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanSubscription, svcEcho, svcWeb)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)

			markCertificate(ns, "echo", "True")
			Eventually(func() string { return readyOf(tenant).Message }, timeout, interval).Should(Equal("certificates not ready: web"))

			markCertificate(ns, svcWeb, "True")
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)
			en := fetch(tenant)
			Expect(en.Status.ObservedGeneration).To(Equal(en.Generation))
			Expect(readyOf(tenant).ObservedGeneration).To(Equal(en.Generation))

			markCertificate(ns, svcWeb, "False")
			Eventually(func() string { return readyOf(tenant).Message }, timeout, interval).Should(Equal("certificates not ready: web"))
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)
		})

		It("reports NamespaceNotReady while the namespace terminates", func() {
			tenant := uniqueTenant()
			create(tenant, tlmv1alpha1.PlanFree, svcEcho)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)

			// envtest runs no namespace controller, so the namespace stays Terminating.
			Expect(k8sClient.Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "tenant-" + tenant}})).To(Succeed())
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonNamespaceNotReady)
		})
	})

	Describe("update", func() {
		It("adds and removes services", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanFree, svcEcho, svcWeb)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)
			before := resourceVersions(ns)

			By("adding a service")
			updateEN(tenant, func(en *tlmv1alpha1.ExtendedNamespace) { en.Spec.Services = []string{svcEcho, svcWeb, svcAPI} })
			Eventually(func() error {
				_, err := getCert(ns, svcAPI)
				return err
			}, timeout, interval).Should(Succeed())
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: svcAPI}, &corev1.ServiceAccount{})).To(Succeed())
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: svcAPI}, &rbacv1.Role{})).To(Succeed())
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: svcAPI}, &rbacv1.RoleBinding{})).To(Succeed())
			after := resourceVersions(ns)
			for k, rv := range before {
				Expect(after).To(HaveKeyWithValue(k, rv), "existing child %s must not change", k)
			}

			By("removing a service")
			updateEN(tenant, func(en *tlmv1alpha1.ExtendedNamespace) { en.Spec.Services = []string{svcEcho, svcAPI} })
			Eventually(func() bool {
				_, err := getCert(ns, svcWeb)
				return apierrors.IsNotFound(err)
			}, timeout, interval).Should(BeTrue())
			Expect(exists(&corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svcWeb}})).To(BeFalse())
			Expect(exists(&rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svcWeb}})).To(BeFalse())
			Expect(exists(&rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svcWeb}})).To(BeFalse())
			for _, svc := range []string{svcEcho, svcAPI} {
				Expect(exists(&corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svc}})).To(BeTrue())
				_, err := getCert(ns, svc)
				Expect(err).NotTo(HaveOccurred())
			}
		})

		It("keeps a service-labelled object it does not control when the service is dropped", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanFree, svcEcho, svcWeb)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)

			serviceLabels := map[string]string{labelManagedBy: fieldOwner, labelService: svcWeb}
			foreignSA := &corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: "foreign-sa", Labels: serviceLabels}}
			foreignRole := &rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: "foreign-role", Labels: serviceLabels}}
			Expect(k8sClient.Create(ctx, foreignSA)).To(Succeed())
			Expect(k8sClient.Create(ctx, foreignRole)).To(Succeed())

			updateEN(tenant, func(en *tlmv1alpha1.ExtendedNamespace) { en.Spec.Services = []string{svcEcho} })

			Eventually(func() bool {
				return exists(&corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svcWeb}})
			}, timeout, interval).Should(BeFalse())
			// Prune deletes one kind after another, so the Role can outlive the ServiceAccount for a moment.
			Eventually(func() bool {
				return exists(&rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svcWeb}})
			}, timeout, interval).Should(BeFalse())

			// The dropped service's own children are gone, so a prune pass has run; ours must have survived it.
			Expect(exists(foreignSA)).To(BeTrue())
			Expect(exists(foreignRole)).To(BeTrue())
		})

		It("switches plan label, quota and limit range", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanFree)
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)

			updateEN(tenant, func(en *tlmv1alpha1.ExtendedNamespace) { en.Spec.Plan = tlmv1alpha1.PlanSubscription })

			Eventually(func(g Gomega) {
				namespace := &corev1.Namespace{}
				g.Expect(k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespace)).To(Succeed())
				g.Expect(namespace.Labels).To(HaveKeyWithValue(labelPlan, "subscription"))
				quota := &corev1.ResourceQuota{}
				g.Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: "tenant-quota"}, quota)).To(Succeed())
				g.Expect(qty(quota.Spec.Hard, corev1.ResourceRequestsMemory)).To(Equal("4Gi"))
				g.Expect(qty(quota.Spec.Hard, corev1.ResourcePods)).To(Equal("30"))
				g.Expect(qty(quota.Spec.Hard, corev1.ResourceLimitsCPU)).To(Equal("6"))
				for _, name := range []string{"allow-from-cnpg-operator", egressPolicy} {
					g.Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: name}, &networkingv1.NetworkPolicy{})).To(Succeed())
				}
				lr := &corev1.LimitRange{}
				g.Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: "tenant-limits"}, lr)).To(Succeed())
				g.Expect(qty(lr.Spec.Limits[0].Max, corev1.ResourceMemory)).To(Equal("1Gi"))
			}, timeout, interval).Should(Succeed())
		})
	})

	Describe("CloudNativePG policies", func() {
		It("recreates a deleted policy", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanFree)
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)

			np := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: egressPolicy}}
			Expect(k8sClient.Delete(ctx, np)).To(Succeed())
			Eventually(func() bool { return exists(&networkingv1.NetworkPolicy{ObjectMeta: np.ObjectMeta}) }, timeout, interval).Should(BeTrue())
		})

		It("follows a change of the API server address in every tenant", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanFree)
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)

			slice := apiServerSlice()
			orig := slice.DeepCopy()
			DeferCleanup(func() { Expect(k8sClient.Update(ctx, restoreSlice(orig))).To(Succeed()) })
			slice.Endpoints = []discoveryv1.Endpoint{{Addresses: []string{"10.200.0.7", "10.200.0.3"}}}
			Expect(k8sClient.Update(ctx, slice)).To(Succeed())

			Eventually(func(g Gomega) {
				np := &networkingv1.NetworkPolicy{}
				g.Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: egressPolicy}, np)).To(Succeed())
				g.Expect(egressTargets(np)).To(Equal([]string{
					fmt.Sprintf("10.200.0.3/32:%d", *slice.Ports[0].Port), fmt.Sprintf("10.200.0.7/32:%d", *slice.Ports[0].Port)}))
			}, timeout, interval).Should(Succeed())
		})

		It("reports APIServerEndpointsUnavailable and applies nothing when the slice has no address", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			slice := apiServerSlice()
			orig := slice.DeepCopy()
			DeferCleanup(func() { Expect(k8sClient.Update(ctx, restoreSlice(orig))).To(Succeed()) })
			slice.Endpoints = nil
			Expect(k8sClient.Update(ctx, slice)).To(Succeed())

			create(tenant, tlmv1alpha1.PlanFree)
			expectReason(tenant, metav1.ConditionFalse, reasonAPIServerEndpointsUnavailable)
			Expect(exists(&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}})).To(BeFalse())

			Expect(k8sClient.Update(ctx, restoreSlice(orig))).To(Succeed())
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)
		})
	})

	Describe("tenant operator access and mail egress", func() {
		policy := func(ns, name string) *networkingv1.NetworkPolicy {
			return &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}}
		}
		withLists := func(tenant string) {
			GinkgoHelper()
			en := newEN(tenant, tlmv1alpha1.PlanFree, svcEcho, svcWeb, svcAPI)
			en.UID = ""
			en.Spec.MailEgress = []string{svcWeb, svcEcho}
			en.Spec.OperatorAccess = []tlmv1alpha1.ServicePorts{
				{Service: svcWeb, Ports: []int32{9000, 8443}},
				{Service: svcEcho, Ports: []int32{8443}},
			}
			Expect(k8sClient.Create(ctx, en)).To(Succeed())
			DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, en))).To(Succeed()) })
		}
		expectPolicies := func(ns string) {
			GinkgoHelper()
			Eventually(func(g Gomega) {
				mail := policy(ns, policyEgressMail)
				g.Expect(k8sClient.Get(ctx, client.ObjectKeyFromObject(mail), mail)).To(Succeed())
				g.Expect(mail.Spec.PodSelector.MatchExpressions).To(Equal([]metav1.LabelSelectorRequirement{
					{Key: labelService, Operator: metav1.LabelSelectorOpIn, Values: []string{svcEcho, svcWeb}}}))
				g.Expect(mail.Spec.PolicyTypes).To(Equal([]networkingv1.PolicyType{networkingv1.PolicyTypeEgress}))
				g.Expect(mail.Spec.Egress).To(HaveLen(1))
				g.Expect(mail.Spec.Egress[0].To).To(Equal([]networkingv1.NetworkPolicyPeer{{
					NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{labelNamespaceName: "platform-mail"}},
					PodSelector:       &metav1.LabelSelector{MatchLabels: map[string]string{labelAppName: "mailpit"}},
				}}))
				g.Expect(portsOf(mail.Spec.Egress[0].Ports)).To(Equal([]string{"TCP/1025"}))

				op := policy(ns, policyFromTenantOperator)
				g.Expect(k8sClient.Get(ctx, client.ObjectKeyFromObject(op), op)).To(Succeed())
				g.Expect(op.Spec.PodSelector.MatchExpressions).To(Equal([]metav1.LabelSelectorRequirement{
					{Key: labelService, Operator: metav1.LabelSelectorOpIn, Values: []string{svcEcho, svcWeb}}}))
				g.Expect(op.Spec.PolicyTypes).To(Equal([]networkingv1.PolicyType{networkingv1.PolicyTypeIngress}))
				g.Expect(op.Spec.Ingress).To(HaveLen(1))
				g.Expect(op.Spec.Ingress[0].From).To(Equal([]networkingv1.NetworkPolicyPeer{{
					NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{labelNamespaceName: wantOperatorNS}},
					PodSelector:       &metav1.LabelSelector{MatchLabels: map[string]string{labelAppName: wantOperatorName}},
				}}))
				g.Expect(portsOf(op.Spec.Ingress[0].Ports)).To(Equal([]string{"TCP/8443", "TCP/9000"}))
			}, timeout, interval).Should(Succeed())
		}

		It("writes both policies, changes nothing on a forced re-reconcile, and removes them when the lists empty", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			withLists(tenant)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)
			expectPolicies(ns)

			By("re-reconciling after an annotation touch without changing any child")
			time.Sleep(time.Second)
			before := resourceVersions(ns)
			updateEN(tenant, func(en *tlmv1alpha1.ExtendedNamespace) { en.Annotations = map[string]string{"example.test/touch": "1"} })
			_, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
			Expect(err).NotTo(HaveOccurred())
			Consistently(func() map[string]string { return resourceVersions(ns) }, time.Second, interval).Should(Equal(before))

			By("emptying both lists")
			updateEN(tenant, func(en *tlmv1alpha1.ExtendedNamespace) { en.Spec.MailEgress, en.Spec.OperatorAccess = nil, nil })
			Eventually(func() bool { return exists(policy(ns, policyEgressMail)) }, timeout, interval).Should(BeFalse())
			Eventually(func() bool { return exists(policy(ns, policyFromTenantOperator)) }, timeout, interval).Should(BeFalse())
			Expect(exists(policy(ns, "default-deny"))).To(BeTrue())
		})

		It("recreates a manually deleted policy", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			withLists(tenant)
			expectPolicies(ns)

			Expect(k8sClient.Delete(ctx, policy(ns, policyEgressMail))).To(Succeed())
			Expect(k8sClient.Delete(ctx, policy(ns, policyFromTenantOperator))).To(Succeed())
			expectPolicies(ns)
		})

		It("binds the tenant operator to the secrets ClusterRole", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanFree, svcEcho)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)

			rb := &rbacv1.RoleBinding{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: wantOperatorName}, rb)).To(Succeed())
			Expect(rb.RoleRef).To(Equal(rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: kindClusterRole, Name: wantSecretsRole}))
			Expect(rb.Subjects).To(Equal([]rbacv1.Subject{{Kind: rbacv1.ServiceAccountKind, Namespace: wantOperatorNS, Name: wantOperatorName}}))
			Expect(rb.Labels).To(Equal(map[string]string{labelManagedBy: fieldOwner, labelTenant: tenant}))
			Expect(metav1.IsControlledBy(rb, fetch(tenant))).To(BeTrue())
		})

		DescribeTable("the CEL subset rule",
			func(edit func(*tlmv1alpha1.ExtendedNamespaceSpec), wantErr string) {
				en := newEN(uniqueTenant(), tlmv1alpha1.PlanFree, svcEcho, svcWeb)
				en.UID = ""
				edit(&en.Spec)
				err := k8sClient.Create(ctx, en, client.DryRunAll)
				if wantErr == "" {
					Expect(err).NotTo(HaveOccurred())
					return
				}
				Expect(apierrors.IsInvalid(err)).To(BeTrue(), "%v", err)
				Expect(err).To(MatchError(ContainSubstring(wantErr)))
			},
			Entry("accepts subsets", func(s *tlmv1alpha1.ExtendedNamespaceSpec) {
				s.MailEgress = []string{svcWeb}
				s.OperatorAccess = []tlmv1alpha1.ServicePorts{{Service: svcEcho, Ports: []int32{8443}}}
			}, ""),
			Entry("rejects a mailEgress item outside services", func(s *tlmv1alpha1.ExtendedNamespaceSpec) {
				s.MailEgress = []string{svcWeb, svcAPI}
			}, "every mailEgress item must be one of spec.services"),
			Entry("rejects an operatorAccess service outside services", func(s *tlmv1alpha1.ExtendedNamespaceSpec) {
				s.OperatorAccess = []tlmv1alpha1.ServicePorts{{Service: svcAPI, Ports: []int32{8443}}}
			}, "every operatorAccess service must be one of spec.services"),
			Entry("rejects mailEgress without services", func(s *tlmv1alpha1.ExtendedNamespaceSpec) {
				s.Services = nil
				s.MailEgress = []string{svcEcho}
			}, "every mailEgress item must be one of spec.services"),
		)
	})

	Describe("reserved service names", func() {
		It("issues nothing for a reserved name, reports ReservedServiceName, and converges once the spec drops it", func() {
			const forged, builtin, collector = "tlm-tenant-operator", "default", "otel-collector"
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			en := newEN(tenant, tlmv1alpha1.PlanFree, svcEcho, forged, builtin, collector)
			en.UID = ""
			en.Spec.MailEgress = []string{svcEcho, forged}
			en.Spec.OperatorAccess = []tlmv1alpha1.ServicePorts{{Service: forged, Ports: []int32{8443}}, {Service: svcEcho, Ports: []int32{8443}}}
			Expect(k8sClient.Create(ctx, en)).To(Succeed())
			DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, en))).To(Succeed()) })

			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonReservedServiceName)
			Expect(readyOf(tenant).Message).To(ContainSubstring(forged + ", " + builtin + ", " + collector))
			_, err := getCert(ns, svcEcho)
			Expect(err).NotTo(HaveOccurred(), "the allowed service still gets its certificate")
			for _, name := range []string{forged, builtin, collector} {
				_, err := getCert(ns, name)
				Expect(apierrors.IsNotFound(err)).To(BeTrue(), "Certificate %s", name)
				Expect(exists(&rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}})).To(BeFalse(), "Role %s", name)
			}
			Expect(exists(&corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: forged}})).To(BeFalse())
			rb := &rbacv1.RoleBinding{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: forged}, rb)).To(Succeed())
			Expect(rb.RoleRef.Kind).To(Equal("ClusterRole"), "the only %s object is the secrets binding", forged)
			Expect(rb.Labels).NotTo(HaveKey(labelService))
			for _, name := range []string{policyEgressMail, policyFromTenantOperator} {
				np := &networkingv1.NetworkPolicy{}
				Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: name}, np)).To(Succeed())
				Expect(np.Spec.PodSelector.MatchExpressions).To(Equal([]metav1.LabelSelectorRequirement{
					{Key: labelService, Operator: metav1.LabelSelectorOpIn, Values: []string{svcEcho}}}), "policy %s", name)
			}

			By("dropping the reserved names")
			Eventually(func() error {
				en := fetch(tenant)
				en.Spec.Services = []string{svcEcho}
				en.Spec.MailEgress = []string{svcEcho}
				en.Spec.OperatorAccess = []tlmv1alpha1.ServicePorts{{Service: svcEcho, Ports: []int32{8443}}}
				return k8sClient.Update(ctx, en)
			}, timeout, interval).Should(Succeed())
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)
		})

		It("filters a reserved name that is only in mailEgress or operatorAccess", func() {
			const forged = "tlm-tenant-operator"
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			en := newEN(tenant, tlmv1alpha1.PlanFree, svcEcho)
			en.UID = ""
			en.Spec.MailEgress = []string{svcEcho}
			en.Spec.OperatorAccess = []tlmv1alpha1.ServicePorts{{Service: svcEcho, Ports: []int32{8443}}}
			Expect(k8sClient.Create(ctx, en)).To(Succeed())
			DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, en))).To(Succeed()) })
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)

			for name, mut := range map[string]func(*tlmv1alpha1.ExtendedNamespace){
				"mailEgress only": func(e *tlmv1alpha1.ExtendedNamespace) { e.Spec.MailEgress = append(e.Spec.MailEgress, forged) },
				"operatorAccess only": func(e *tlmv1alpha1.ExtendedNamespace) {
					e.Spec.OperatorAccess = append(e.Spec.OperatorAccess, tlmv1alpha1.ServicePorts{Service: forged, Ports: []int32{8443}})
				},
			} {
				By(name)
				// The CRD's membership rules refuse this, so we hand the spec to converge directly, as a
				// CRD applied without those rules would.
				bad := fetch(tenant)
				mut(bad)
				Expect(apierrors.IsInvalid(k8sClient.Update(ctx, bad.DeepCopy(), client.DryRunAll))).To(BeTrue(), name)

				cond, err := reconciler.converge(ctx, bad)
				Expect(err).NotTo(HaveOccurred())
				Expect(cond.Reason).To(Equal(tlmv1alpha1.ExtendedNamespaceReasonReservedServiceName), name)
				Expect(cond.Message).To(ContainSubstring(forged))
				for _, policy := range []string{policyEgressMail, policyFromTenantOperator} {
					np := &networkingv1.NetworkPolicy{}
					Expect(k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: policy}, np)).To(Succeed())
					Expect(np.Spec.PodSelector.MatchExpressions).To(Equal([]metav1.LabelSelectorRequirement{
						{Key: labelService, Operator: metav1.LabelSelectorOpIn, Values: []string{svcEcho}}}), "%s: policy %s", name, policy)
				}
			}
		})
	})

	Describe("namespace conflict", func() {
		It("refuses to adopt a namespace it does not control", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			Expect(k8sClient.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}})).To(Succeed())

			create(tenant, tlmv1alpha1.PlanFree, svcEcho)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonNamespaceConflict)

			namespace := &corev1.Namespace{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespace)).To(Succeed())
			Expect(namespace.OwnerReferences).To(BeEmpty())
			Expect(namespace.Labels).NotTo(HaveKey(labelTenant))
			Expect(namespacedChildren(ns)).To(BeEmpty())
		})
	})

	Describe("apply failure", func() {
		It("returns the error and reports Ready=False with reason ApplyFailed", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanFree)
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)

			// A RoleBinding whose roleRef differs from ours: roleRef is immutable, so the API server
			// rejects the apply, and it keeps rejecting it for every reconcile.
			Expect(k8sClient.Create(ctx, &rbacv1.RoleBinding{
				ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svcEcho},
				RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: kindClusterRole, Name: "view"},
			})).To(Succeed())

			updateEN(tenant, func(en *tlmv1alpha1.ExtendedNamespace) { en.Spec.Services = []string{svcEcho} })

			Eventually(func() error {
				_, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
				return err
			}, timeout, interval).Should(MatchError(ContainSubstring("applying desired state")))

			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonApplyFailed)
			Expect(readyOf(tenant).Message).To(ContainSubstring("roleRef"))
		})
	})

	Describe("idempotency", func() {
		It("changes nothing on repeated reconciles", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			create(tenant, tlmv1alpha1.PlanSubscription, svcEcho)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)
			markCertificate(ns, "echo", "True")
			expectReason(tenant, metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady)
			// Let the reconcile triggered by our own status write settle.
			Eventually(func() bool { return fetch(tenant).Status.ObservedGeneration == fetch(tenant).Generation }, timeout, interval).Should(BeTrue())
			time.Sleep(time.Second)

			namespaceBefore := &corev1.Namespace{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespaceBefore)).To(Succeed())
			enBefore := fetch(tenant)
			childrenBefore := resourceVersions(ns)

			for range 2 {
				_, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
				Expect(err).NotTo(HaveOccurred())
			}

			namespaceAfter := &corev1.Namespace{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespaceAfter)).To(Succeed())
			Expect(namespaceAfter.ResourceVersion).To(Equal(namespaceBefore.ResourceVersion))
			Expect(fetch(tenant).ResourceVersion).To(Equal(enBefore.ResourceVersion))
			Expect(resourceVersions(ns)).To(Equal(childrenBefore))
		})
	})

	Describe("delete", func() {
		It("treats an ExtendedNamespace the garbage collector already removed as done", func() {
			tenant := uniqueTenant()
			now := metav1.Now()
			gone := &tlmv1alpha1.ExtendedNamespace{
				ObjectMeta: metav1.ObjectMeta{Name: tenant, DeletionTimestamp: &now, Finalizers: []string{metav1.FinalizerDeleteDependents}},
				Spec:       tlmv1alpha1.ExtendedNamespaceSpec{TenantName: tenant},
			}
			Expect(reconciler.reportTermination(ctx, gone)).To(Succeed())
		})

		It("reports Terminating with the namespace's deletion conditions, and applies and prunes nothing", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			en := newEN(tenant, tlmv1alpha1.PlanFree, svcEcho)
			en.UID = ""
			// Stands in for the foregroundDeletion finalizer, which only the garbage collector clears.
			en.Finalizers = []string{"example.test/hold"}
			Expect(k8sClient.Create(ctx, en)).To(Succeed())
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)

			Expect(k8sClient.Delete(ctx, en)).To(Succeed())
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonTerminating)
			Expect(readyOf(tenant).Message).To(Equal("namespace " + ns + " is not deleted yet"))

			By("applying and pruning nothing: a deleted child stays deleted, the others keep their versions")
			var sa *corev1.ServiceAccount
			for _, o := range namespacedChildren(ns) {
				if s, ok := o.(*corev1.ServiceAccount); ok && s.Name == svcEcho {
					sa = s
				}
			}
			Expect(sa).NotTo(BeNil())
			Expect(k8sClient.Delete(ctx, sa)).To(Succeed())
			versions := resourceVersions(ns)
			_, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
			Expect(err).NotTo(HaveOccurred())
			Consistently(func() map[string]string { return resourceVersions(ns) }, 2*time.Second, interval).Should(Equal(versions))
			Expect(exists(&corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: svcEcho}})).To(BeFalse())

			By("carrying the True deletion conditions of the terminating namespace")
			Expect(k8sClient.Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}})).To(Succeed())
			blocking := "Some content in the namespace has finalizers remaining: helm.sdk.operatorframework.io/uninstall-release in 1 resource instances"
			Eventually(func() error {
				namespace := &corev1.Namespace{}
				if err := k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespace); err != nil {
					return err
				}
				namespace.Status.Conditions = []corev1.NamespaceCondition{
					{Type: corev1.NamespaceDeletionDiscoveryFailure, Status: corev1.ConditionFalse, Reason: "ResourcesDiscovered", Message: "All resources successfully discovered"},
					{Type: corev1.NamespaceFinalizersRemaining, Status: corev1.ConditionTrue, Reason: "SomeFinalizersRemain", Message: blocking},
				}
				return k8sClient.Status().Update(ctx, namespace)
			}, timeout, interval).Should(Succeed())
			Eventually(func() string { return readyOf(tenant).Message }, timeout, interval).
				Should(Equal("namespace " + ns + " is terminating: " + blocking))

			By("saying so once the namespace is gone")
			cs, err := kubernetes.NewForConfig(cfg)
			Expect(err).NotTo(HaveOccurred())
			Eventually(func(g Gomega) {
				namespace, err := cs.CoreV1().Namespaces().Get(ctx, ns, metav1.GetOptions{})
				if apierrors.IsNotFound(err) {
					return
				}
				g.Expect(err).NotTo(HaveOccurred())
				if len(namespace.Spec.Finalizers) > 0 {
					namespace.Spec.Finalizers = nil
					_, err = cs.CoreV1().Namespaces().Finalize(ctx, namespace, metav1.UpdateOptions{})
					g.Expect(err).NotTo(HaveOccurred())
				}
				g.Expect(client.IgnoreNotFound(cs.CoreV1().Namespaces().Delete(ctx, ns, metav1.DeleteOptions{}))).To(Succeed())
				_, err = cs.CoreV1().Namespaces().Get(ctx, ns, metav1.GetOptions{})
				g.Expect(apierrors.IsNotFound(err)).To(BeTrue())
			}, timeout, interval).Should(Succeed())
			Eventually(func() string { return readyOf(tenant).Message }, timeout, interval).Should(Equal("namespace " + ns + " is gone"))
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonTerminating)

			Eventually(func() error {
				e := fetch(tenant)
				e.Finalizers = nil
				return k8sClient.Update(ctx, e)
			}, timeout, interval).Should(Succeed())
			Eventually(func() bool {
				return apierrors.IsNotFound(k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, &tlmv1alpha1.ExtendedNamespace{}))
			}, timeout, interval).Should(BeTrue())
		})

		It("reconciles a deleted ExtendedNamespace without error and leaves GC to Kubernetes", func() {
			tenant := uniqueTenant()
			ns := "tenant-" + tenant
			en := create(tenant, tlmv1alpha1.PlanFree, svcEcho)
			expectReason(tenant, metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady)

			// envtest has no garbage collector, so we prove the GC inputs: a controller reference
			// with blockOwnerDeletion to this UID on the Namespace and every namespaced child.
			namespace := &corev1.Namespace{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{Name: ns}, namespace)).To(Succeed())
			for _, o := range append(namespacedChildren(ns), namespace) {
				ref := metav1.GetControllerOf(o)
				Expect(ref).NotTo(BeNil(), "%T %s", o, o.GetName())
				Expect(ref.UID).To(Equal(en.UID))
				Expect(ref.Kind).To(Equal("ExtendedNamespace"))
				Expect(*ref.Controller).To(BeTrue())
				Expect(*ref.BlockOwnerDeletion).To(BeTrue())
			}

			Expect(k8sClient.Delete(ctx, en)).To(Succeed())
			Eventually(func() bool {
				return apierrors.IsNotFound(k8sClient.Get(ctx, client.ObjectKeyFromObject(en), &tlmv1alpha1.ExtendedNamespace{}))
			}, timeout, interval).Should(BeTrue())

			result, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: tenant}})
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(ctrl.Result{}))
		})
	})
})
