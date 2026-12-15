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

package ingress

import (
	"fmt"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
)

// Reasons of the IngressReady condition.
const (
	ReasonNoIngressPaths              = "NoIngressPaths"
	ReasonRouteAccepted               = "RouteAccepted"
	ReasonPathConflict                = "PathConflict"
	ReasonRoutePending                = "RoutePending"
	ReasonRouteNotAccepted            = "RouteNotAccepted"
	ReasonBackendTLSPolicyPending     = "BackendTLSPolicyPending"
	ReasonBackendTLSPolicyNotAccepted = "BackendTLSPolicyNotAccepted"
	// ReasonRouteConflict means an HTTPRoute or BackendTLSPolicy of our name has another owner.
	ReasonRouteConflict = "RouteConflict"
	// ReasonSubdomainConflict means an older Tenant holds the subdomain (ADR 0001 decision 42).
	ReasonSubdomainConflict = "SubdomainConflict"
)

const (
	condAccepted     = "Accepted"
	condResolvedRefs = "ResolvedRefs"
	// reasonBackendNotFound is the Gateway API reason for a backend Service that doesn't exist yet.
	reasonBackendNotFound = "BackendNotFound"
)

// RouteReady reads status.parents for our Gateway. It needs Accepted=True and ResolvedRefs=True,
// both for the route's current generation. A missing backend Service counts as pending.
func RouteReady(route *unstructured.Unstructured, gw GatewayRef) (ready bool, reason, message string) {
	id := fmt.Sprintf("HTTPRoute %s/%s", route.GetNamespace(), route.GetName())
	conds, found := statusFor(route, "parents", "parentRef", gw)
	if !found || !current(conds, route.GetGeneration()) {
		return false, ReasonRoutePending, fmt.Sprintf("%s has no status from %s/%s for generation %d", id, gw.Namespace, gw.Name, route.GetGeneration())
	}
	for _, t := range []string{condAccepted, condResolvedRefs} {
		c := meta.FindStatusCondition(conds, t)
		if c == nil {
			return false, ReasonRoutePending, fmt.Sprintf("%s has no %s condition from %s/%s", id, t, gw.Namespace, gw.Name)
		}
		if c.Status == metav1.ConditionTrue {
			continue
		}
		msg := fmt.Sprintf("%s: %s=%s %s: %s", id, t, c.Status, c.Reason, c.Message)
		if t == condResolvedRefs && c.Reason == reasonBackendNotFound {
			return false, ReasonRoutePending, msg
		}
		return false, ReasonRouteNotAccepted, msg
	}
	return true, ReasonRouteAccepted, fmt.Sprintf("%s accepted by %s/%s (listener %s)", id, gw.Namespace, gw.Name, gw.Listener)
}

// PolicyReady reads status.ancestors for our Gateway. It needs Accepted=True, and ResolvedRefs=True
// when the controller reports it.
func PolicyReady(p *unstructured.Unstructured, gw GatewayRef) (ready bool, reason, message string) {
	id := fmt.Sprintf("BackendTLSPolicy %s/%s", p.GetNamespace(), p.GetName())
	conds, found := statusFor(p, "ancestors", "ancestorRef", gw)
	if !found || !current(conds, p.GetGeneration()) {
		return false, ReasonBackendTLSPolicyPending, fmt.Sprintf("%s: no status from %s/%s", id, gw.Namespace, gw.Name)
	}
	accepted := meta.FindStatusCondition(conds, condAccepted)
	if accepted == nil {
		return false, ReasonBackendTLSPolicyPending, fmt.Sprintf("%s: no status from %s/%s", id, gw.Namespace, gw.Name)
	}
	for _, c := range []*metav1.Condition{accepted, meta.FindStatusCondition(conds, condResolvedRefs)} {
		if c != nil && c.Status != metav1.ConditionTrue {
			return false, ReasonBackendTLSPolicyNotAccepted, fmt.Sprintf("%s: %s=%s %s: %s", id, c.Type, c.Status, c.Reason, c.Message)
		}
	}
	return true, "", id + " accepted"
}

// RouteObserved reports whether our Gateway has written route status for its current generation.
// Until it has, a route that isn't ready is still being programmed, not failing.
func RouteObserved(route *unstructured.Unstructured, gw GatewayRef) bool {
	conds, found := statusFor(route, "parents", "parentRef", gw)
	return found && current(conds, route.GetGeneration())
}

// PolicyObserved is RouteObserved for a BackendTLSPolicy.
func PolicyObserved(p *unstructured.Unstructured, gw GatewayRef) bool {
	conds, found := statusFor(p, "ancestors", "ancestorRef", gw)
	return found && current(conds, p.GetGeneration())
}

// statusFor returns the conditions of the status.<list> entry whose <refKey> names our Gateway.
func statusFor(u *unstructured.Unstructured, list, refKey string, gw GatewayRef) ([]metav1.Condition, bool) {
	entries, _, _ := unstructured.NestedSlice(u.Object, "status", list)
	for _, e := range entries {
		m, ok := e.(map[string]any)
		if !ok {
			continue
		}
		ref, _ := m[refKey].(map[string]any)
		name, _ := ref["name"].(string)
		ns, _ := ref["namespace"].(string)
		if name != gw.Name || (ns != "" && ns != gw.Namespace) {
			continue
		}
		raw, _ := m["conditions"].([]any)
		return readiness.ParseConditions(raw), true
	}
	return nil, false
}

// current reports whether no condition is for an older generation.
func current(conds []metav1.Condition, generation int64) bool {
	for _, c := range conds {
		if c.ObservedGeneration != 0 && c.ObservedGeneration < generation {
			return false
		}
	}
	return true
}
