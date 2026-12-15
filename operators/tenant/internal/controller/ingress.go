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
	"fmt"
	"slices"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// errNotControlled marks an object that exists under our name and another owner.
var errNotControlled = errors.New("exists and is not controlled by this Tenant")

// reconcileIngress applies one HTTPRoute and one BackendTLSPolicy per routed blueprint, both named
// after it, deletes the ones no longer needed (including the single "tenant" route of earlier
// builds), and returns IngressReady and whether a not-ready IngressReady is still in progress: no
// routed child yet, or the Gateway hasn't written status for the current generation. declared says
// whether any applicable blueprint declares spec.ingress; routed lists those whose child CR exists.
func (r *Reconciler) reconcileIngress(ctx context.Context, t *tlmv1alpha1.Tenant, declared bool,
	routed []ingress.RoutedService) (metav1.Condition, bool, error) {
	gen := t.Generation
	cond := func(ready bool, reason, msg string) metav1.Condition {
		return rollup.Condition(tlmv1alpha1.TenantConditionIngressReady, ready, reason, msg, gen)
	}
	failed := func(err error) (metav1.Condition, bool, error) {
		if errors.Is(err, errNotControlled) {
			return cond(false, ingress.ReasonRouteConflict, err.Error()), false, errConfiguration
		}
		return cond(false, rollup.ReasonApplyFailed, err.Error()), false, err
	}
	ns := tenantNamespace(t.Name)
	owner := ownerRef(t)
	host := t.Spec.Subdomain + "." + r.Config.RootDomain
	routes, conflicts := ingress.HTTPRoutes(owner, ns, host, r.Gateway, routed, func(bp string) map[string]string {
		return serviceLabels(t.Name, bp)
	})

	keep := map[string]bool{}
	policies := make([]*unstructured.Unstructured, 0, len(routes))
	for _, route := range routes {
		bp := route.GetName()
		keep[bp] = true
		p := ingress.BackendTLSPolicy(owner, ns, bp, serviceLabels(t.Name, bp))
		if err := r.applyOwned(ctx, t, p); err != nil {
			return failed(err)
		}
		policies = append(policies, p)
		if err := r.applyOwned(ctx, t, route); err != nil {
			return failed(err)
		}
	}
	for _, gvk := range []schema.GroupVersionKind{ingress.HTTPRouteGVK, ingress.BackendTLSPolicyGVK} {
		if err := r.deleteOwned(ctx, t, gvk, keep); err != nil {
			return failed(err)
		}
	}

	switch {
	case len(conflicts) > 0:
		return cond(false, ingress.ReasonPathConflict, ingress.ConflictMessage(conflicts)), false, errConfiguration
	case !declared:
		return cond(true, ingress.ReasonNoIngressPaths, "no applicable blueprint declares spec.ingress"), false, nil
	case len(routes) == 0:
		return cond(false, ingress.ReasonRoutePending, "no routed blueprint has a child CR yet"), true, nil
	}
	return ingressStatus(routes, policies, r.Gateway, cond)
}

// ingressStatus rolls up every route and policy. Precedence: a route not accepted, a policy not
// accepted, a route pending, a policy pending, then accepted. Pending is in progress while the
// Gateway hasn't written status for the object's current generation.
func ingressStatus(routes, policies []*unstructured.Unstructured, gw ingress.GatewayRef,
	cond func(bool, string, string) metav1.Condition) (metav1.Condition, bool, error) {
	type pending struct{ reason, msg string }
	var routePending, policyPending *pending
	allInProgress := true
	for _, route := range routes {
		ok, reason, msg := ingress.RouteReady(route, gw)
		switch {
		case ok:
		case reason == ingress.ReasonRouteNotAccepted:
			return cond(false, reason, msg), false, nil
		default:
			observed := ingress.RouteObserved(route, gw)
			allInProgress = allInProgress && !observed
			if routePending == nil {
				routePending = &pending{reason, msg}
			}
		}
	}
	for _, p := range policies {
		ok, reason, msg := ingress.PolicyReady(p, gw)
		switch {
		case ok:
		case reason == ingress.ReasonBackendTLSPolicyNotAccepted:
			return cond(false, reason, msg), false, nil
		default:
			observed := ingress.PolicyObserved(p, gw)
			allInProgress = allInProgress && !observed
			if policyPending == nil {
				policyPending = &pending{reason, msg}
			}
		}
	}
	if routePending != nil {
		return cond(false, routePending.reason, routePending.msg), allInProgress, nil
	}
	if policyPending != nil {
		return cond(false, policyPending.reason, policyPending.msg), allInProgress, nil
	}
	return cond(true, ingress.ReasonRouteAccepted, fmt.Sprintf("%d HTTPRoutes accepted by %s/%s (listener %s); %d BackendTLSPolicies accepted",
		len(routes), gw.Namespace, gw.Name, gw.Listener, len(policies))), false, nil
}

// observeIngress reports IngressReady from the routes and policies that already exist, without
// writing any, while the namespace isn't ready. Routes that already serve keep their status.
func (r *Reconciler) observeIngress(ctx context.Context, t *tlmv1alpha1.Tenant, declared bool) (metav1.Condition, bool, error) {
	cond := func(ready bool, reason, msg string) metav1.Condition {
		return rollup.Condition(tlmv1alpha1.TenantConditionIngressReady, ready, reason, msg, t.Generation)
	}
	if !declared {
		return cond(true, ingress.ReasonNoIngressPaths, "no applicable blueprint declares spec.ingress"), false, nil
	}
	routes, err := r.listControlled(ctx, t, ingress.HTTPRouteGVK)
	if err != nil {
		return cond(false, rollup.ReasonApplyFailed, err.Error()), false, err
	}
	if len(routes) == 0 {
		return cond(false, ingress.ReasonRoutePending, "waiting for NamespaceReady"), true, nil
	}
	policies, err := r.listControlled(ctx, t, ingress.BackendTLSPolicyGVK)
	if err != nil {
		return cond(false, rollup.ReasonApplyFailed, err.Error()), false, err
	}
	return ingressStatus(routes, policies, r.Gateway, cond)
}

// listControlled lists the objects of gvk in the tenant namespace that this Tenant controls.
func (r *Reconciler) listControlled(ctx context.Context, t *tlmv1alpha1.Tenant, gvk schema.GroupVersionKind) ([]*unstructured.Unstructured, error) {
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(gvk.GroupVersion().WithKind(gvk.Kind + "List"))
	if err := r.List(ctx, list, client.InNamespace(tenantNamespace(t.Name)), client.MatchingLabelsSelector{Selector: ownedSelector(t.Name)}); err != nil {
		return nil, fmt.Errorf("listing %s: %w", gvk.Kind, err)
	}
	var out []*unstructured.Unstructured
	for i := range list.Items {
		if metav1.IsControlledBy(&list.Items[i], t) {
			out = append(out, &list.Items[i])
		}
	}
	return out, nil
}

// applyOwned server-side applies u unless another owner controls an object of that name.
// The applied object, with its status, is written back into u.
func (r *Reconciler) applyOwned(ctx context.Context, t *tlmv1alpha1.Tenant, u *unstructured.Unstructured) error {
	id := fmt.Sprintf("%s %s/%s", u.GetKind(), u.GetNamespace(), u.GetName())
	existing, found, err := r.getObject(ctx, u.GroupVersionKind(), u.GetNamespace(), u.GetName())
	if err != nil {
		return fmt.Errorf("reading %s: %w", id, err)
	}
	if found && !metav1.IsControlledBy(existing, t) {
		return fmt.Errorf("%s %w", id, errNotControlled)
	}
	if err := r.Apply(ctx, client.ApplyConfigurationFromUnstructured(u), client.FieldOwner(FieldOwner), client.ForceOwnership); err != nil {
		return fmt.Errorf("applying %s: %w", id, err)
	}
	return nil
}

// deleteOwned deletes the objects of gvk in the tenant namespace that this Tenant controls,
// except those whose service label is in keep.
func (r *Reconciler) deleteOwned(ctx context.Context, t *tlmv1alpha1.Tenant, gvk schema.GroupVersionKind, keep map[string]bool) error {
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(gvk.GroupVersion().WithKind(gvk.Kind + "List"))
	if err := r.List(ctx, list, client.InNamespace(tenantNamespace(t.Name)), client.MatchingLabelsSelector{Selector: ownedSelector(t.Name)}); err != nil {
		return fmt.Errorf("listing %s: %w", gvk.Kind, err)
	}
	for i := range list.Items {
		item := &list.Items[i]
		if !metav1.IsControlledBy(item, t) || keep[item.GetLabels()[labelService]] {
			continue
		}
		if err := r.Delete(ctx, item); client.IgnoreNotFound(err) != nil {
			return fmt.Errorf("deleting %s %s/%s: %w", gvk.Kind, item.GetNamespace(), item.GetName(), err)
		}
		logf.FromContext(ctx).Info("deleted ingress object", "kind", gvk.Kind, "name", item.GetName())
	}
	return nil
}

// subdomainHolder returns the Tenant that holds t's subdomain (ADR 0001 decision 42). We read t
// live, so it replaces any cached copy of itself; the cache may not have it yet.
func (r *Reconciler) subdomainHolder(ctx context.Context, t *tlmv1alpha1.Tenant) (string, error) {
	list := &tlmv1alpha1.TenantList{}
	if err := r.List(ctx, list, client.MatchingFields{admission.SubdomainIndex: t.Spec.Subdomain}); err != nil {
		return "", fmt.Errorf("listing Tenants with subdomain %s: %w", t.Spec.Subdomain, err)
	}
	claimants := slices.DeleteFunc(list.Items, func(c tlmv1alpha1.Tenant) bool { return c.Name == t.Name })
	return admission.SubdomainHolder(append(claimants, *t)), nil
}

// yieldSubdomain removes the routes and policies of a Tenant whose subdomain an older Tenant
// holds. Its namespace and child CRs stay, so it can take over the host when the holder goes.
func (rn *run) yieldSubdomain(ctx context.Context, holder string) metav1.Condition {
	t := rn.t
	for _, gvk := range []schema.GroupVersionKind{ingress.HTTPRouteGVK, ingress.BackendTLSPolicyGVK} {
		if err := rn.r.deleteOwned(ctx, t, gvk, nil); err != nil {
			rn.addErr(err)
			return rollup.Condition(tlmv1alpha1.TenantConditionIngressReady, false, rollup.ReasonApplyFailed, err.Error(), t.Generation)
		}
	}
	// No error and no requeue: the Tenant watch enqueues us when a claimant is created or deleted.
	return rollup.Condition(tlmv1alpha1.TenantConditionIngressReady, false, ingress.ReasonSubdomainConflict,
		fmt.Sprintf("subdomain %s is held by Tenant %s, which was created first; this Tenant gets no HTTPRoute until %s is deleted",
			t.Spec.Subdomain, holder, holder), t.Generation)
}
