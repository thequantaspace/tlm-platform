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
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"github.com/prometheus/client_golang/prometheus"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	eventsv1 "k8s.io/api/events/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	ctrlmetrics "sigs.k8s.io/controller-runtime/pkg/metrics"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
)

const (
	timeout  = 20 * time.Second
	interval = 100 * time.Millisecond

	exampleV1    = "example.test/v1"
	kindWidget   = "Widget"
	kindGizmo    = "Gizmo"
	kindGadget   = "Gadget"
	kindDoodad   = "Doodad"
	bpAlpha      = "alpha"
	condDeployed = "Deployed"
	statusTrue   = "True"
	statusFalse  = "False"
	keyStatus    = "status"

	groupExample    = "example.test"
	keyTenantName   = "tenantName"
	keySize         = "size"
	keyConditions   = "conditions"
	keyName         = "name"
	keyApp          = "app"
	kindGateway     = "Gateway"
	keyNamespace    = "namespace"
	keyLimit        = "limit"
	tierBeta        = "beta"
	keyGroup        = "group"
	keyTier         = "tier"
	keyKind         = "kind"
	gatewayAPIGroup = "gateway.networking.k8s.io"
)

var (
	widgetGVK = schema.GroupVersionKind{Group: groupExample, Version: "v1", Kind: kindWidget}
	gizmoGVK  = schema.GroupVersionKind{Group: groupExample, Version: "v1", Kind: kindGizmo}
	gadgetGVK = schema.GroupVersionKind{Group: groupExample, Version: "v1", Kind: kindGadget}
	relicGVK  = schema.GroupVersionKind{Group: groupExample, Version: "v1", Kind: "Relic"}
	doodadV1  = schema.GroupVersionKind{Group: groupExample, Version: "v1", Kind: kindDoodad}
	doodadV2  = schema.GroupVersionKind{Group: groupExample, Version: "v2", Kind: kindDoodad}
)

var counter atomic.Int32

// unique gives every case its own names, so cases never share a tenant or a blueprint.
func unique(prefix string) string { return fmt.Sprintf("%s%d", prefix, counter.Add(1)) }

// --- blueprints

type bpOpt func(*tlmv1alpha1.ServiceBlueprint)

func dependsOn(deps ...string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.DependsOn = deps }
}

func routes(paths ...tlmv1alpha1.IngressPath) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.Ingress = paths }
}

func exactPath(p string) tlmv1alpha1.IngressPath {
	return tlmv1alpha1.IngressPath{Path: p, PathType: tlmv1alpha1.IngressPathTypeExact, ServicePort: 8443}
}

func target(apiVersion, kind string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.Target = tlmv1alpha1.BlueprintTarget{APIVersion: apiVersion, Kind: kind}
	}
}

func optIn() bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.DefaultEnablement = tlmv1alpha1.DefaultEnablementOptIn }
}

func mapping(m map[string]string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.ValueMapping = m }
}

func newBlueprint(name string, opts ...bpOpt) *tlmv1alpha1.ServiceBlueprint {
	bp := &tlmv1alpha1.ServiceBlueprint{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec: tlmv1alpha1.ServiceBlueprintSpec{
			Target:            tlmv1alpha1.BlueprintTarget{APIVersion: exampleV1, Kind: kindWidget},
			Eligibility:       tlmv1alpha1.Eligibility{Plans: []tlmv1alpha1.Plan{tlmv1alpha1.PlanFree, tlmv1alpha1.PlanSubscription}},
			DefaultEnablement: tlmv1alpha1.DefaultEnablementOptOut,
			ValueMapping: map[string]string{
				keyTenantName:  "tenant.name",
				"replicaCount": "plan.replicas",
				keySize:        "plan.size",
				"label":        "fixed",
			},
			Readiness: tlmv1alpha1.Readiness{Condition: condDeployed},
		},
	}
	for _, o := range opts {
		o(bp)
	}
	return bp
}

func createBlueprint(name string, opts ...bpOpt) *tlmv1alpha1.ServiceBlueprint {
	GinkgoHelper()
	bp := newBlueprint(name, opts...)
	Expect(k8sClient.Create(ctx, bp)).To(Succeed())
	DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, bp))).To(Succeed()) })
	return bp
}

func updateBlueprint(name string, mutate func(*tlmv1alpha1.ServiceBlueprint)) {
	GinkgoHelper()
	Eventually(func() error {
		bp := &tlmv1alpha1.ServiceBlueprint{}
		if err := k8sClient.Get(ctx, types.NamespacedName{Name: name}, bp); err != nil {
			return err
		}
		mutate(bp)
		return k8sClient.Update(ctx, bp)
	}, timeout, interval).Should(Succeed())
}

// --- tenants

func newTenant(name string, plan tlmv1alpha1.Plan) *tlmv1alpha1.Tenant {
	return &tlmv1alpha1.Tenant{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec: tlmv1alpha1.TenantSpec{
			DisplayName: name,
			Subdomain:   name,
			Plan:        plan,
			Admin:       tlmv1alpha1.TenantAdmin{FirstName: "Test", LastName: "Admin", Email: "admin@example.test"},
		},
	}
}

func createTenant(t *tlmv1alpha1.Tenant) {
	GinkgoHelper()
	Expect(k8sClient.Create(ctx, t)).To(Succeed())
	DeferCleanup(func() { deleteTenant(t.Name) })
}

// deleteTenant deletes the Tenant and stands in for the garbage collector until our finalizer is
// gone: envtest runs none, so the foreground delete of the ExtendedNamespace would never finish.
func deleteTenant(name string) {
	GinkgoHelper()
	t := &tlmv1alpha1.Tenant{ObjectMeta: metav1.ObjectMeta{Name: name}}
	Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, t))).To(Succeed())
	Eventually(func() bool {
		releaseEN(name)
		return apierrors.IsNotFound(k8sClient.Get(ctx, types.NamespacedName{Name: name}, &tlmv1alpha1.Tenant{}))
	}, timeout, interval).Should(BeTrue(), "Tenant %s is still there", name)
}

// releaseEN does the garbage collector's part of a foreground delete: it deletes the
// ExtendedNamespace if needed and removes its foregroundDeletion finalizer, so it goes.
func releaseEN(tenant string) {
	GinkgoHelper()
	en := &tlmv1alpha1.ExtendedNamespace{}
	err := k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, en)
	if apierrors.IsNotFound(err) {
		return
	}
	Expect(err).NotTo(HaveOccurred())
	if en.DeletionTimestamp.IsZero() {
		Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, en, client.PropagationPolicy(metav1.DeletePropagationForeground)))).To(Succeed())
		return
	}
	patch := client.MergeFromWithOptions(en.DeepCopy(), client.MergeFromWithOptimisticLock{})
	en.Finalizers = slices.DeleteFunc(en.Finalizers, func(f string) bool { return f == metav1.FinalizerDeleteDependents })
	err = k8sClient.Patch(ctx, en, patch)
	Expect(apierrors.IsNotFound(err) || apierrors.IsConflict(err) || err == nil).To(BeTrue(), "releasing ExtendedNamespace %s: %v", tenant, err)
}

func expectTenantGone(name string) {
	GinkgoHelper()
	Eventually(func() bool {
		return apierrors.IsNotFound(k8sClient.Get(ctx, types.NamespacedName{Name: name}, &tlmv1alpha1.Tenant{}))
	}, timeout, interval).Should(BeTrue(), "Tenant %s is still there", name)
}

// tenantEvents lists the notes of the events of reason about Tenant name.
func tenantEvents(name, reason string) []string {
	GinkgoHelper()
	list := &eventsv1.EventList{}
	Expect(k8sClient.List(ctx, list)).To(Succeed())
	var out []string
	for _, e := range list.Items {
		if e.Regarding.Kind != "Tenant" || e.Regarding.Name != name || e.Reason != reason {
			continue
		}
		// The recorder folds a repeated event into a series, so a repeat shows as a count.
		n := 1
		if e.Series != nil {
			n = int(e.Series.Count)
		}
		for range n {
			out = append(out, e.Type+": "+e.Note)
		}
	}
	return out
}

// deletingGauge reads tlm_tenants_deleting by state from the running manager's collector.
func deletingGauge() map[string]float64 {
	GinkgoHelper()
	reg := prometheus.NewPedanticRegistry()
	Expect(reg.Register(collector)).To(Succeed())
	families, err := reg.Gather()
	Expect(err).NotTo(HaveOccurred())
	out := map[string]float64{}
	for _, f := range families {
		for _, m := range f.GetMetric() {
			out[m.GetLabel()[0].GetValue()] = m.GetGauge().GetValue()
		}
	}
	return out
}

// deletionCount is the sample count of tlm_tenant_deletion_duration_seconds.
func deletionCount() uint64 {
	GinkgoHelper()
	families, err := ctrlmetrics.Registry.Gather()
	Expect(err).NotTo(HaveOccurred())
	for _, f := range families {
		if f.GetName() == "tlm_tenant_deletion_duration_seconds" {
			return f.GetMetric()[0].GetHistogram().GetSampleCount()
		}
	}
	return 0
}

func getTenant(name string) *tlmv1alpha1.Tenant {
	GinkgoHelper()
	t := &tlmv1alpha1.Tenant{}
	Expect(k8sClient.Get(ctx, types.NamespacedName{Name: name}, t)).To(Succeed())
	return t
}

func updateTenant(name string, mutate func(*tlmv1alpha1.Tenant)) {
	GinkgoHelper()
	Eventually(func() error {
		t := &tlmv1alpha1.Tenant{}
		if err := k8sClient.Get(ctx, types.NamespacedName{Name: name}, t); err != nil {
			return err
		}
		mutate(t)
		return k8sClient.Update(ctx, t)
	}, timeout, interval).Should(Succeed())
}

func feature(enabled bool, params map[string]any) tlmv1alpha1.FeatureSpec {
	f := tlmv1alpha1.FeatureSpec{Enabled: &enabled}
	if params != nil {
		raw, err := json.Marshal(params)
		Expect(err).NotTo(HaveOccurred())
		f.Parameters = &apiextensionsv1.JSON{Raw: raw}
	}
	return f
}

func condOf(tenant, condType string) *metav1.Condition {
	t := &tlmv1alpha1.Tenant{}
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, t); err != nil {
		return nil
	}
	return meta.FindStatusCondition(t.Status.Conditions, condType)
}

// expectCond waits until the condition has the status and reason, and returns it.
func expectCond(tenant, condType string, status metav1.ConditionStatus, reason string) *metav1.Condition {
	GinkgoHelper()
	var c *metav1.Condition
	Eventually(func() string {
		c = condOf(tenant, condType)
		if c == nil {
			return "<missing>"
		}
		return string(c.Status) + "/" + c.Reason + ": " + c.Message
	}, timeout, interval).Should(HavePrefix(string(status) + "/" + reason + ":"))
	return c
}

func svcCond(bp string) string { return tlmv1alpha1.ServiceReadyConditionType(bp) }

func expectPhase(tenant string, phase tlmv1alpha1.TenantPhase) {
	GinkgoHelper()
	Eventually(func() tlmv1alpha1.TenantPhase {
		t := &tlmv1alpha1.Tenant{}
		if err := k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, t); err != nil {
			return ""
		}
		return t.Status.Phase
	}, timeout, interval).Should(Equal(phase))
}

// --- the extended namespace operator's part, simulated

func getEN(tenant string) *tlmv1alpha1.ExtendedNamespace {
	GinkgoHelper()
	en := &tlmv1alpha1.ExtendedNamespace{}
	Eventually(func() error { return k8sClient.Get(ctx, types.NamespacedName{Name: tenant}, en) }, timeout, interval).Should(Succeed())
	return en
}

// setNamespaceReady creates tenant-<t> and reports the ExtendedNamespace Ready with the given reason.
func setNamespaceReady(tenant string, ready bool, reason, message string) {
	GinkgoHelper()
	ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: tenantNamespace(tenant)}}
	Expect(client.IgnoreAlreadyExists(k8sClient.Create(ctx, ns))).To(Succeed())
	status := metav1.ConditionFalse
	if ready {
		status = metav1.ConditionTrue
	}
	Eventually(func() error {
		en := getEN(tenant)
		meta.SetStatusCondition(&en.Status.Conditions, metav1.Condition{
			Type: tlmv1alpha1.ExtendedNamespaceConditionReady, Status: status, Reason: reason, Message: message,
			ObservedGeneration: en.Generation,
		})
		en.Status.ObservedGeneration = en.Generation
		return k8sClient.Status().Update(ctx, en)
	}, timeout, interval).Should(Succeed())
}

func namespaceReady(tenant string) {
	GinkgoHelper()
	setNamespaceReady(tenant, true, tlmv1alpha1.ExtendedNamespaceReasonReady, "namespace and prerequisites are ready")
}

// --- child CRs and the Helm operator's part, simulated

func childOf(gvk schema.GroupVersionKind, ns, name string) (*unstructured.Unstructured, error) {
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(gvk)
	return u, k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: name}, u)
}

func waitChild(gvk schema.GroupVersionKind, ns, name string) *unstructured.Unstructured {
	GinkgoHelper()
	var u *unstructured.Unstructured
	Eventually(func() error {
		var err error
		u, err = childOf(gvk, ns, name)
		return err
	}, timeout, interval).Should(Succeed())
	return u
}

func childGone(gvk schema.GroupVersionKind, ns, name string) bool {
	_, err := childOf(gvk, ns, name)
	return apierrors.IsNotFound(err)
}

func expectNoChild(gvk schema.GroupVersionKind, ns, name string) {
	GinkgoHelper()
	Eventually(func() bool { return childGone(gvk, ns, name) }, timeout, interval).Should(BeTrue())
}

func helmCondition(condType, status string) map[string]any {
	return map[string]any{"type": condType, keyStatus: status, "reason": "Test", "message": condType + " " + status,
		"lastTransitionTime": metav1.Now().UTC().Format(time.RFC3339)}
}

// setChildStatus writes a Helm-operator-style status. manifestObjs are "Kind/name" pairs in ns.
func setChildStatus(gvk schema.GroupVersionKind, ns, name string, conditions []any, manifestObjs ...string) {
	GinkgoHelper()
	docs := make([]string, 0, len(manifestObjs)+2)
	for _, o := range manifestObjs {
		kind, objName, _ := strings.Cut(o, "/")
		apiVersion := "apps/v1"
		if kind == kindGadget {
			apiVersion = exampleV1
		}
		docs = append(docs, fmt.Sprintf("---\n# Source: chart/templates/%s.yaml\napiVersion: %s\nkind: %s\nmetadata:\n  name: %s\n", objName, apiVersion, kind, objName))
	}
	// A ConfigMap and an object of another namespace are in the release too; readiness ignores both.
	docs = append(docs, "---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: settings\n",
		"---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: elsewhere\n  namespace: other\n")
	Eventually(func() error {
		u, err := childOf(gvk, ns, name)
		if err != nil {
			return err
		}
		u.Object[keyStatus] = map[string]any{
			keyConditions:     conditions,
			"deployedRelease": map[string]any{keyName: name, "manifest": strings.Join(docs, "")},
		}
		return k8sClient.Status().Update(ctx, u)
	}, timeout, interval).Should(Succeed())
}

func deployed(gvk schema.GroupVersionKind, ns, name string, manifestObjs ...string) {
	GinkgoHelper()
	setChildStatus(gvk, ns, name, []any{helmCondition(condDeployed, statusTrue)}, manifestObjs...)
}

// setDeployment creates Deployment ns/name with one replica if needed, and sets its status.
// The rollout completed, as the deployment controller reports it, so losing a pod is a failure.
func setDeployment(ns, name string, ready int32) {
	GinkgoHelper()
	setDeploymentStatus(ns, name, ready, reasonNewReplicaSetAvailable)
}

// rollDeployment simulates the Helm operator upgrading the release: the pod template changes, so the
// generation moves, and the deployment controller reports the new ReplicaSet as progressing.
func rollDeployment(ns, name string) {
	GinkgoHelper()
	Eventually(func() error {
		d := &appsv1.Deployment{}
		if err := k8sClient.Get(ctx, types.NamespacedName{Namespace: ns, Name: name}, d); err != nil {
			return err
		}
		d.Spec.Template.Annotations = map[string]string{"example.test/revision": time.Now().Format(time.RFC3339Nano)}
		return k8sClient.Update(ctx, d)
	}, timeout, interval).Should(Succeed())
	setDeploymentStatus(ns, name, 0, "ReplicaSetUpdated")
}

const reasonNewReplicaSetAvailable = "NewReplicaSetAvailable"

func setDeploymentStatus(ns, name string, ready int32, progressing string) {
	GinkgoHelper()
	updated := int32(1)
	replicas := int32(1)
	d := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}}
	err := k8sClient.Get(ctx, client.ObjectKeyFromObject(d), d)
	if apierrors.IsNotFound(err) {
		labels := map[string]string{keyApp: name}
		d.Spec = appsv1.DeploymentSpec{
			Replicas: &replicas,
			Selector: &metav1.LabelSelector{MatchLabels: labels},
			Template: corev1.PodTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{Labels: labels},
				Spec:       corev1.PodSpec{Containers: []corev1.Container{{Name: keyApp, Image: "example.test/app:1"}}},
			},
		}
		Expect(k8sClient.Create(ctx, d)).To(Succeed())
	} else {
		Expect(err).NotTo(HaveOccurred())
	}
	Eventually(func() error {
		if err := k8sClient.Get(ctx, client.ObjectKeyFromObject(d), d); err != nil {
			return err
		}
		d.Status = appsv1.DeploymentStatus{ObservedGeneration: d.Generation, Replicas: replicas, ReadyReplicas: ready,
			UpdatedReplicas: updated, AvailableReplicas: ready,
			Conditions: []appsv1.DeploymentCondition{{Type: appsv1.DeploymentProgressing, Status: corev1.ConditionTrue, Reason: progressing}}}
		return k8sClient.Status().Update(ctx, d)
	}, timeout, interval).Should(Succeed())
}

// makeReady makes the blueprint's Widget Deployed with one rolled-out Deployment named after it.
func makeReady(gvk schema.GroupVersionKind, ns, name string) {
	GinkgoHelper()
	waitChild(gvk, ns, name)
	setDeployment(ns, name, 1)
	deployed(gvk, ns, name, "Deployment/"+name)
}

// --- Gateway status, simulated

func gatewayCondition(condType, status, reason string, generation int64) map[string]any {
	return map[string]any{"type": condType, keyStatus: status, "reason": reason, "message": condType,
		"observedGeneration": generation, "lastTransitionTime": metav1.Now().UTC().Format(time.RFC3339)}
}

// getRoute waits for blueprint bp's HTTPRoute, which is named after it.
func getRoute(ns, bp string) *unstructured.Unstructured {
	GinkgoHelper()
	return waitChild(ingress.HTTPRouteGVK, ns, bp)
}

func routeRules(ns, bp string) []any {
	u, err := childOf(ingress.HTTPRouteGVK, ns, bp)
	if err != nil {
		return nil
	}
	r, _, _ := unstructured.NestedSlice(u.Object, "spec", "rules")
	return r
}

func setRouteStatus(ns, bp string, accepted, resolved, resolvedReason string) {
	GinkgoHelper()
	Eventually(func() error {
		u, err := childOf(ingress.HTTPRouteGVK, ns, bp)
		if err != nil {
			return err
		}
		g := u.GetGeneration()
		u.Object[keyStatus] = map[string]any{"parents": []any{map[string]any{
			"parentRef": map[string]any{keyGroup: gatewayAPIGroup, keyKind: kindGateway,
				keyNamespace: testGateway.Namespace, keyName: testGateway.Name, "sectionName": testGateway.Listener},
			"controllerName": "example.test/gateway-controller",
			keyConditions: []any{
				gatewayCondition("Accepted", accepted, "Accepted", g),
				gatewayCondition("ResolvedRefs", resolved, resolvedReason, g),
			},
		}}}
		return k8sClient.Status().Update(ctx, u)
	}, timeout, interval).Should(Succeed())
}

func setPolicyStatus(ns, name, accepted string) {
	GinkgoHelper()
	Eventually(func() error {
		u, err := childOf(ingress.BackendTLSPolicyGVK, ns, name)
		if err != nil {
			return err
		}
		g := u.GetGeneration()
		u.Object[keyStatus] = map[string]any{"ancestors": []any{map[string]any{
			"ancestorRef": map[string]any{keyGroup: gatewayAPIGroup, keyKind: kindGateway,
				keyNamespace: testGateway.Namespace, keyName: testGateway.Name},
			"controllerName": "example.test/gateway-controller",
			keyConditions: []any{
				gatewayCondition("Accepted", accepted, "Accepted", g),
				gatewayCondition("ResolvedRefs", statusTrue, "ResolvedRefs", g),
			},
		}}}
		return k8sClient.Status().Update(ctx, u)
	}, timeout, interval).Should(Succeed())
}

// acceptIngress has the Gateway accept the route and the policy of every routed blueprint.
func acceptIngress(ns string, routed ...string) {
	GinkgoHelper()
	for _, bp := range routed {
		getRoute(ns, bp)
		setRouteStatus(ns, bp, statusTrue, statusTrue, "ResolvedRefs")
		waitChild(ingress.BackendTLSPolicyGVK, ns, bp)
		setPolicyStatus(ns, bp, statusTrue)
	}
}

func expectControlledBy(obj metav1.Object, t *tlmv1alpha1.Tenant) {
	GinkgoHelper()
	ref := metav1.GetControllerOf(obj)
	Expect(ref).NotTo(BeNil(), "%s has no controller", obj.GetName())
	Expect(ref.Kind).To(Equal("Tenant"))
	Expect(ref.Name).To(Equal(t.Name))
	Expect(ref.UID).To(Equal(t.UID))
	Expect(ref.BlockOwnerDeletion).To(HaveValue(BeTrue()))
}

func appliedByUs(obj metav1.Object) bool {
	for _, mf := range obj.GetManagedFields() {
		if mf.Manager == FieldOwner && mf.Operation == metav1.ManagedFieldsOperationApply {
			return true
		}
	}
	return false
}

func jsonValue(v any) *apiextensionsv1.JSON {
	raw, err := json.Marshal(v)
	Expect(err).NotTo(HaveOccurred())
	return &apiextensionsv1.JSON{Raw: raw}
}

// servicesChanged waits for the ExtendedNamespace to list services, then reports it Ready again.
func servicesChanged(tenant string, services ...string) {
	GinkgoHelper()
	Eventually(func() []string { return getEN(tenant).Spec.Services }, timeout, interval).Should(ConsistOf(services))
	namespaceReady(tenant)
}

// setStatefulSet creates StatefulSet ns/name with two replicas, all ready and updated, at the given revisions.
func setStatefulSet(ns, name, current, update string) {
	GinkgoHelper()
	s := &appsv1.StatefulSet{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}}
	if err := k8sClient.Get(ctx, client.ObjectKeyFromObject(s), s); apierrors.IsNotFound(err) {
		labels := map[string]string{keyApp: name}
		replicas := int32(2)
		s.Spec = appsv1.StatefulSetSpec{
			Replicas: &replicas,
			Selector: &metav1.LabelSelector{MatchLabels: labels},
			Template: corev1.PodTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{Labels: labels},
				Spec:       corev1.PodSpec{Containers: []corev1.Container{{Name: keyApp, Image: "example.test/app:1"}}},
			},
		}
		Expect(k8sClient.Create(ctx, s)).To(Succeed())
	}
	Eventually(func() error {
		if err := k8sClient.Get(ctx, client.ObjectKeyFromObject(s), s); err != nil {
			return err
		}
		s.Status = appsv1.StatefulSetStatus{ObservedGeneration: s.Generation, Replicas: 2, ReadyReplicas: 2, UpdatedReplicas: 2,
			AvailableReplicas: 2, CurrentRevision: current, UpdateRevision: update}
		return k8sClient.Status().Update(ctx, s)
	}, timeout, interval).Should(Succeed())
}

// recordStatuses watches the Tenant and returns a func that lists every status it was written with since.
func recordStatuses(tenant string) func() []tlmv1alpha1.TenantStatus {
	GinkgoHelper()
	wc, err := client.NewWithWatch(cfg, client.Options{Scheme: k8sClient.Scheme()})
	Expect(err).NotTo(HaveOccurred())
	w, err := wc.Watch(ctx, &tlmv1alpha1.TenantList{}, client.MatchingFields{"metadata.name": tenant})
	Expect(err).NotTo(HaveOccurred())
	DeferCleanup(w.Stop)

	var mu sync.Mutex
	var seen []tlmv1alpha1.TenantStatus
	go func() {
		defer GinkgoRecover()
		for ev := range w.ResultChan() {
			if t, ok := ev.Object.(*tlmv1alpha1.Tenant); ok {
				mu.Lock()
				seen = append(seen, *t.Status.DeepCopy())
				mu.Unlock()
			}
		}
	}()
	return func() []tlmv1alpha1.TenantStatus {
		mu.Lock()
		defer mu.Unlock()
		return slices.Clone(seen)
	}
}

// recordPhases is recordStatuses reduced to the sequence of distinct phases.
func recordPhases(tenant string) func() []tlmv1alpha1.TenantPhase {
	GinkgoHelper()
	statuses := recordStatuses(tenant)
	return func() []tlmv1alpha1.TenantPhase {
		var out []tlmv1alpha1.TenantPhase
		for _, st := range statuses() {
			if st.Phase != "" && (len(out) == 0 || out[len(out)-1] != st.Phase) {
				out = append(out, st.Phase)
			}
		}
		return out
	}
}

// staleTenantClient answers every Tenant read with a fixed earlier copy, as a lagging cache would.
type staleTenantClient struct {
	client.Client
	tenant *tlmv1alpha1.Tenant
}

func (c staleTenantClient) Get(ctx context.Context, key client.ObjectKey, obj client.Object, opts ...client.GetOption) error {
	if t, ok := obj.(*tlmv1alpha1.Tenant); ok && key.Name == c.tenant.Name {
		c.tenant.DeepCopyInto(t)
		return nil
	}
	return c.Client.Get(ctx, key, obj, opts...)
}
